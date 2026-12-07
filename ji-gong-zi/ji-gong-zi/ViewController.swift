import UIKit
import WebKit

/// 单页应用：全屏 WKWebView 加载打包进 App 的 App__UI_v7.html。
/// 不联网、不登录、不推送；数据存在 WebView 的 localStorage 里，随 App 保留。
/// 自动备份仅写 App 文稿；手动导出由系统分享菜单处理。
class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler {
    private var webView: WKWebView!
    private var pendingDownloadURL: URL?

    // MARK: - 本地自动备份
    private let backupFileName = "记工资-自动备份.json"
    private let localSuccessKey = "autoBackupLastLocalDate"
    private let localErrorKey = "localAutoBackupLastError"
    private let backupQueue = DispatchQueue(label: "com.ktv.wage.backup", qos: .utility)
    private var backupInProgress = false
    private var backupAgain = false
    private var pendingBackup: DispatchWorkItem?
    private var pageReady = false

    private enum BackupFailure: LocalizedError {
        case noData, noLocalDirectory, emptyOverwrite, ledgerState(String)
        var errorDescription: String? {
            switch self {
            case .noData: return "未取得有效账本"
            case .noLocalDirectory: return "找不到 App 文稿目录"
            case .emptyOverwrite: return "暂无有效记录，保留原有备份"
            case .ledgerState(let reason): return reason
            }
        }
    }

    // Retire only the old external configuration. Never remove or modify any backup file.
    private func removeLegacyExternalSettings() {
        let defaults = UserDefaults.standard
        for key in ["autoBackupFileBookmark", "autoBackupFolderBookmark", "autoBackupTargetKind",
                    "autoBackupExternalFileName", "autoBackupFolderName", "autoBackupFolderDeclined",
                    "autoBackupLastExternalDate", "autoBackupConfigurationError", "autoBackupLastError",
                    "autoBackupLastDestination", "autoBackupLastDate"] {
            defaults.removeObject(forKey: key)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        removeLegacyExternalSettings()
        // 页面深色底（#0a0b0e），启动瞬间不闪白
        view.backgroundColor = UIColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1)

        let config = WKWebViewConfiguration()
        // 默认网站数据仓库：localStorage 等数据随 App 持久保存，重启还在
        config.websiteDataStore = .default()
        // 保存账本及手动导出通过此通道通知原生
        config.userContentController.add(self, name: "backup")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // 页面自己处理滚动，整页不回弹、不左右晃
        webView.scrollView.bounces = false
        webView.scrollView.alwaysBounceVertical = false
        webView.scrollView.alwaysBounceHorizontal = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        self.webView = webView
        loadApp()
        // 保存数据后及时备份；进入后台时尽力补写。
        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func loadApp() {
        guard let url = Bundle.main.url(forResource: "App__UI_v7", withExtension: "html") else { return }
        // 只读本地文件，不联网；允许读取同目录下的资源
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    // MARK: - 自动备份（默认静默，不在启动时打断用户）
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageReady = true
        pushBackupStatus()
        scheduleBackupAfterSave()
    }

    @objc private func appDidEnterBackground() {
        pendingBackup?.cancel()
        pendingBackup = nil
        writeBackup()
    }

    private func scheduleBackupAfterSave() {
        guard pageReady else { return }
        pendingBackup?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingBackup = nil
            self?.writeBackup()
        }
        pendingBackup = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    // 只接受完整 v1 账本，不用解析失败/未初始化的空数据覆盖旧备份。
    nonisolated private static func validatedBackup(_ value: Any?, allowEmpty: Bool = false) throws -> Data {
        guard let json = value as? String, !json.isEmpty,
              let root = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              root["v"] as? Int == 1, root["settings"] is [String: Any],
              let records = root["records"] as? [String: Any],
              let attendance = root["attendance"] as? [String: Any],
              records.values.allSatisfy({ $0 is [String: Any] }) else {
            throw BackupFailure.noData
        }
        guard allowEmpty || !records.isEmpty || !attendance.isEmpty else { throw BackupFailure.emptyOverwrite }
        return Data(json.utf8)
    }

    // JS returns an explicit state so a fresh ledger is not confused with an unreadable one.
    private func prepareBackup(completion: @escaping (Result<Data, Error>) -> Void) {
        webView.evaluateJavaScript("window.getBackupPreparation()") { result, error in
            do {
                if let error = error { throw error }
                guard let json = result as? String,
                      let root = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                      let state = root["state"] as? String else { throw BackupFailure.noData }
                switch state {
                case "ready":
                    completion(.success(try Self.validatedBackup(root["json"])))
                case "empty":
                    throw BackupFailure.emptyOverwrite
                case "saveFailed", "notSaved":
                    throw BackupFailure.ledgerState("本机账本尚未成功保存。请先手动导出，避免丢失数据。")
                case "invalid":
                    throw BackupFailure.ledgerState("原账本格式无法识别，旧文件保留。请先检查或恢复备份。")
                case "unreadable":
                    throw BackupFailure.ledgerState("无法读取本机账本，请重启 App 后再试。")
                default:
                    throw BackupFailure.noData
                }
            } catch { completion(.failure(error)) }
        }
    }

    // Serialize snapshots so an older write can never overtake a newer write.
    private func writeBackup() {
        guard pageReady else { return }
        if backupInProgress {
            backupAgain = true
            return
        }
        backupInProgress = true
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        let finishBackground = {
            if bgTask != .invalid {
                let id = bgTask
                bgTask = .invalid
                UIApplication.shared.endBackgroundTask(id)
            }
        }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "wage-local-backup") { finishBackground() }
        let finish = { [weak self] in
            finishBackground()
            guard let self = self else { return }
            self.backupInProgress = false
            if self.backupAgain {
                self.backupAgain = false
                self.writeBackup()
            }
        }
        prepareBackup { [weak self] result in
            guard let self = self else { finish(); return }
            let data: Data
            do { data = try result.get() }
            catch {
                self.recordBackup(success: false, error: error.localizedDescription)
                finish()
                return
            }
            let name = self.backupFileName
            self.backupQueue.async { [weak self] in
                var problem: String?
                do {
                    guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
                        throw BackupFailure.noLocalDirectory
                    }
                    // Atomic replacement preserves the previous file if the write fails.
                    let file = docs.appendingPathComponent(name)
                    try data.write(to: file, options: [.atomic])
                } catch { problem = error.localizedDescription }
                DispatchQueue.main.async {
                    defer { finish() }
                    self?.recordBackup(success: problem == nil, error: problem)
                }
            }
        }
    }

    private func recordBackup(success: Bool, error: String?) {
        let defaults = UserDefaults.standard
        if success { defaults.set(Date(), forKey: localSuccessKey) }
        if let error = error { defaults.set(error, forKey: localErrorKey) }
        else { defaults.removeObject(forKey: localErrorKey) }
        pushBackupStatus()
    }

    private func showBackupResult(success: Bool, detail: String) {
        guard view.window != nil, presentedViewController == nil, UIApplication.shared.applicationState == .active else { return }
        let alert = UIAlertController(title: success ? "备份已保存" : "备份提示", message: detail, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    private func pushBackupStatus() {
        let defaults = UserDefaults.standard
        var text = "本地自动备份：已开启"
        let fileExists = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent(backupFileName).path) } ?? false
        if fileExists, let date = defaults.object(forKey: localSuccessKey) as? Date {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "M月d日 HH:mm"
            text += "\n上次成功：" + f.string(from: date)
        } else if fileExists {
            text += "\n已有本地备份"
        } else {
            text += "\n尚未生成备份"
        }
        if let error = defaults.string(forKey: localErrorKey) { text += "\n提示：" + error }
        guard let encoded = try? JSONSerialization.data(withJSONObject: [text]),
              let argument = String(data: encoded, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.setAutoBackupStatus && window.setAutoBackupStatus((" + argument + ")[0])", completionHandler: nil)
    }

    // Manual export uses a unique temporary file and the native share sheet.
    // The user chooses where to save the manually exported file.
    private func exportBackup(attempts: Int = 0) {
        guard view.window != nil else { return }
        if presentedViewController != nil {
            if attempts < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.exportBackup(attempts: attempts + 1) }
            }
            return
        }
        webView.evaluateJavaScript("window.getManualBackupJSON()") { [weak self] result, error in
            guard let self = self else { return }
            do {
                if let error = error { throw error }
                let data = try Self.validatedBackup(result, allowEmpty: true)
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyy-MM-dd-HHmmss"
                let file = directory.appendingPathComponent("记工资-备份-" + formatter.string(from: Date()) + ".json")
                try data.write(to: file, options: [.atomic])
                guard self.presentedViewController == nil else { try? FileManager.default.removeItem(at: directory); return }
                let activity = UIActivityViewController(activityItems: [file], applicationActivities: nil)
                activity.popoverPresentationController?.sourceView = self.view
                activity.popoverPresentationController?.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 1, height: 1)
                activity.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: directory) }
                self.present(activity, animated: true)
            } catch {
                self.showBackupResult(success: false, detail: "导出失败：" + error.localizedDescription)
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "backup", message.frameInfo.isMainFrame, let body = message.body as? String else { return }
        if body == "exportBackup" { exportBackup() }
        else if body == "dataSaved" { scheduleBackupAfterSave() }
    }

    // MARK: - JS 对话框（页面里“清空全部”用 confirm()，没有这个代理弹不出来）
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .destructive) { _ in completionHandler(true) })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(alert.textFields?.first?.text) })
        present(alert, animated: true)
    }

    // MARK: - 文件下载（设置里“导出备份”点的是 blob 下载，WKWebView 默认不处理）
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.canShowMIMEType {
            decisionHandler(.allow)
        } else {
            decisionHandler(.download)
        }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(suggestedFilename)
        pendingDownloadURL = url
        completionHandler(url)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let url = pendingDownloadURL else { return }
        pendingDownloadURL = nil
        // 下载完成后弹出分享菜单，让用户存到“文件”或发给自己
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        activity.popoverPresentationController?.sourceView = view
        present(activity, animated: true)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        pendingDownloadURL = nil
    }
}
