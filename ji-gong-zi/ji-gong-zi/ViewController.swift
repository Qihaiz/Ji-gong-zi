import UIKit
import WebKit

/// WKUserContentController 持有代理，使用弱引用避免控制器与 WebView 互相持有。
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

/// 单页应用：全屏 WKWebView 加载打包进 App 的 App__UI_v7.html。
/// 不联网、不登录、不推送；数据存在 WebView 的 localStorage 里，随 App 保留。
/// 自动备份：每次退到后台，把最新数据写一份到用户挑的地方（固定一个文件，每次盖掉重写）；
/// 没挑地方时先写到 App 自己的“文稿”文件夹（在“文件”App 里可见）。
/// 挑地方用系统“存文件”的办法（选文件夹那步在新系统上点不动），记住的是那个文件的书签。
class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler, UIDocumentPickerDelegate {
    private var webView: WKWebView!
    private var pendingDownloadURL: URL?
    private var backupInProgress = false
    private let backupDestinationKey = "autoBackupLastDestination"
    private let backupErrorKey = "autoBackupLastError"

    // MARK: - 自动备份
    private let backupFileName = "记工资-自动备份.json"
    private let backupBookmarkKey = "autoBackupFileBookmark"
    private let backupFolderNameKey = "autoBackupFolderName"
    private let backupDeclinedKey = "autoBackupFolderDeclined"
    private let lastBackupKey = "autoBackupLastDate"
    private var didPromptBackupLocation = false

    override func viewDidLoad() {
        super.viewDidLoad()
        // 页面深色底（#0a0b0e），启动瞬间不闪白
        view.backgroundColor = .systemBackground

        let config = WKWebViewConfiguration()
        // 默认网站数据仓库：localStorage 等数据随 App 持久保存，重启还在
        config.websiteDataStore = .default()
        // 设置页里“选备份文件夹 / 立即备份”按钮通过这个通道调原生
        config.userContentController.add(WeakScriptHandler(self), name: "backup")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // 页面自己处理滚动，整页不回弹、不左右晃
        webView.scrollView.contentInsetAdjustmentBehavior = .never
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
        // 退到后台时写一份备份（用户随后在后台把它划掉也不怕，退后台那一刻已经写好了）
        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func loadApp() {
        guard let url = Bundle.main.url(forResource: "App__UI_v7", withExtension: "html") else {
            let label = UILabel()
            label.text = "找不到记工资页面，请重新安装此版本。"
            label.textAlignment = .center
            label.numberOfLines = 0
            label.frame = view.bounds
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(label)
            return
        }
        // 只读本地文件，不联网；允许读取同目录下的资源
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    // MARK: - 页面加载完成：同步备份状态，第一次用时请用户挑备份位置
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pushBackupStatus()
        if backupFileURL() == nil && !UserDefaults.standard.bool(forKey: backupDeclinedKey) && !didPromptBackupLocation {
            didPromptBackupLocation = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self = self else { return }
                if self.backupFileURL() == nil && !UserDefaults.standard.bool(forKey: self.backupDeclinedKey) && self.presentedViewController == nil && self.view.window != nil {
                    self.promptBackupLocation()
                }
            }
        }
    }

    /// 第一次用：先跟用户说清楚，再请他选一个备份位置（用“存文件”那个办法）
    private func promptBackupLocation() {
        let alert = UIAlertController(title: "自动备份", message: "每次退出，App 会把最新备份写到你选的地方，一个文件，每次覆盖。选一个 iCloud 文件夹（比如你那个记工资）最稳，就算 App 打不开，备份还在。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "去选位置", style: .default) { [weak self] _ in
            self?.presentBackupLocationPicker()
        })
        alert.addAction(UIAlertAction(title: "先存 App 里", style: .cancel) { [weak self] _ in
            guard let self = self else { return }
            UserDefaults.standard.set(true, forKey: self.backupDeclinedKey)
            self.pushBackupStatus()
        })
        present(alert, animated: true)
    }

    // MARK: - 自动备份

    @objc private func appDidEnterBackground() {
        writeBackup()
    }

    /// 把最新数据写到备份文件。固定一个文件名，有旧的就盖掉，不会每天多一个文件。
    /// showResult=true 时（用户点了“立即备份一次”），弹一个框说清楚写好了没有、写到哪了。
    private func validatedJSON(_ result: Any?) -> Data? {
        guard let json = result as? String, !json.isEmpty,
              let value = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let root = value as? [String: Any],
              root["v"] as? Int == 1,
              root["settings"] is [String: Any],
              root["records"] is [String: Any],
              root["attendance"] is [String: Any] else { return nil }
        return Data(json.utf8)
    }

    private func setBackupOutcome(destination: String?, error: String?) {
        let defaults = UserDefaults.standard
        if let destination = destination {
            defaults.set(Date(), forKey: lastBackupKey)
            defaults.set(destination, forKey: backupDestinationKey)
        }
        if let error = error { defaults.set(error, forKey: backupErrorKey) }
        else { defaults.removeObject(forKey: backupErrorKey) }
        pushBackupStatus()
    }

    private func writeBackup(showResult: Bool = false) {
        guard !backupInProgress else {
            if showResult { showBackupResult(success: false, detail: "已有备份正在进行") }
            return
        }
        backupInProgress = true
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        let finish = { [weak self] in
            self?.backupInProgress = false
            if bgTask != .invalid {
                let current = bgTask
                bgTask = .invalid
                UIApplication.shared.endBackgroundTask(current)
            }
        }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "auto-backup") {
            finish()
        }
        webView.evaluateJavaScript("window.getBackupJSON()") { [weak self] result, error in
            defer { finish() }
            guard let self = self, bgTask != .invalid || UIApplication.shared.applicationState == .active else { return }
            guard error == nil, let data = self.validatedJSON(result) else {
                // 账本未初始化或损坏时绝不能用空账本覆盖现有备份。
                self.setBackupOutcome(destination: nil, error: "未取得有效账本；原备份保留")
                if showResult { self.showBackupResult(success: false, detail: "未取得有效账本，原备份保留") }
                return
            }
            let fm = FileManager.default
            let local = fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent(self.backupFileName)
            var localOK = false
            if let local = local {
                do { try data.write(to: local, options: [.atomic]); localOK = true } catch {}
            }
            if let file = self.backupFileURL() {
                let accessed = file.startAccessingSecurityScopedResource()
                defer { if accessed { file.stopAccessingSecurityScopedResource() } }
                var coordinateError: NSError?
                var writeError: Error?
                var wrote = false
                let coordinator = NSFileCoordinator(filePresenter: nil)
                coordinator.coordinate(writingItemAt: file, options: .forReplacing, error: &coordinateError) { target in
                    do {
                        try data.write(to: target, options: [.atomic])
                        wrote = true
                        if let bookmark = try? target.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                            UserDefaults.standard.set(bookmark, forKey: self.backupBookmarkKey)
                            UserDefaults.standard.set(target.deletingLastPathComponent().lastPathComponent, forKey: self.backupFolderNameKey)
                        }
                    } catch { writeError = error }
                }
                if wrote && coordinateError == nil && writeError == nil {
                    let destination = "「" + file.deletingLastPathComponent().lastPathComponent + "」/" + file.lastPathComponent
                    self.setBackupOutcome(destination: destination, error: localOK ? nil : "App 本地镜像写入失败")
                    if showResult { self.showBackupResult(success: true, detail: destination) }
                    return
                }
                let detail = localOK ? "外部位置写入失败；已保存 App 文稿副本，请重新选择位置" : "外部位置和 App 文稿均写入失败"
                self.setBackupOutcome(destination: localOK ? "App 文稿/" + self.backupFileName : nil, error: detail)
                if showResult { self.showBackupResult(success: false, detail: detail) }
                return
            }
            let destination = "App 文稿/" + self.backupFileName
            self.setBackupOutcome(destination: localOK ? destination : nil, error: localOK ? nil : "App 文稿写入失败")
            if showResult { self.showBackupResult(success: localOK, detail: localOK ? destination : "App 文稿写入失败") }
        }
    }

    /// “立即备份”返回实际写入结果。
    private func showBackupResult(success: Bool, detail: String) {
        guard view.window != nil, presentedViewController == nil, UIApplication.shared.applicationState == .active else { return }
        let alert = UIAlertController(title: success ? "备份已保存" : "备份提示", message: detail, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    /// 读出用户挑过的备份文件（没有挑过返回 nil）
    private func backupFileURL() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: backupBookmarkKey) else { return nil }
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            if stale {
                // 文件被移动/改名/删掉后书签失效，丢掉它，下次打开再请用户挑一次
                UserDefaults.standard.removeObject(forKey: backupBookmarkKey)
                UserDefaults.standard.removeObject(forKey: backupFolderNameKey)
                UserDefaults.standard.removeObject(forKey: backupDeclinedKey)
                UserDefaults.standard.set("备份位置书签已失效，请重新选择", forKey: backupErrorKey)
                return nil
            }
            return url
        } catch {
            UserDefaults.standard.removeObject(forKey: backupBookmarkKey)
            UserDefaults.standard.removeObject(forKey: backupFolderNameKey)
            UserDefaults.standard.removeObject(forKey: backupDeclinedKey)
            UserDefaults.standard.set("备份位置不可读取，请重新选择", forKey: backupErrorKey)
            return nil
        }
    }

    /// 请用户选备份位置：用系统“存文件”的办法（就是手动导出备份时那个存文件的界面）。
    /// 用户挑一个地方（比如 iCloud 里的“记工资”），系统会把第一份备份存到那儿；
    /// App 记住这个文件的位置，以后每次退出都直接盖掉重写，不用再挑。
    private func presentBackupLocationPicker() {
        guard presentedViewController == nil, view.window != nil else { return }
        webView.evaluateJavaScript("window.getBackupJSON()") { [weak self] result, error in
            guard let self = self else { return }
            guard error == nil, let data = self.validatedJSON(result) else {
                self.showBackupResult(success: false, detail: "尚无已保存的有效账本。先记一笔或恢复备份，再选自动备份位置。")
                return
            }
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent(self.backupFileName)
            do {
                try FileManager.default.createDirectory(at: temp.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
                try data.write(to: temp, options: [.atomic])
            } catch {
                self.showBackupResult(success: false, detail: "无法生成待保存备份")
                return
            }
            guard self.presentedViewController == nil else { return }
            let picker = UIDocumentPickerViewController(forExporting: [temp], asCopy: true)
            picker.delegate = self
            self.present(picker, animated: true)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        let folderName = url.deletingLastPathComponent().lastPathComponent
        let gotAccess = url.startAccessingSecurityScopedResource()
        defer { if gotAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            // iOS 上书签不用加 withSecurityScope（那是 macOS 才有的），直接用空选项
            let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: backupBookmarkKey)
            UserDefaults.standard.set(folderName, forKey: backupFolderNameKey)
            UserDefaults.standard.set(false, forKey: backupDeclinedKey)
            // 这一份已经由系统存好了，记一笔上次备份时间
            setBackupOutcome(destination: "「" + folderName + "」/" + url.lastPathComponent, error: nil)
            let alert = UIAlertController(title: "已选好位置", message: "以后每次退出，备份都会写到「" + folderName + "」里，文件名：" + url.lastPathComponent + "，每次覆盖。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default))
            present(alert, animated: true)
        } catch {
            // 存书签失败：保持现状，下次打开再问
            let alert = UIAlertController(title: "没记住位置", message: "选好了但没存住，下次打开再选一次就行，备份先存 App 里。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default))
            present(alert, animated: true)
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        if backupFileURL() == nil { UserDefaults.standard.set(true, forKey: backupDeclinedKey) }
        pushBackupStatus()
    }

    /// 把备份状态写回设置页（位置 + 上次备份时间）
    private func pushBackupStatus() {
        let defaults = UserDefaults.standard
        var text: String
        if let file = backupFileURL() {
            text = "自动备份：已选「" + file.deletingLastPathComponent().lastPathComponent + "」/" + file.lastPathComponent
        } else {
            text = "自动备份：App 文稿（可选 iCloud 位置）"
        }
        if let last = defaults.object(forKey: lastBackupKey) as? Date {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            text += " · 上次成功 " + formatter.string(from: last)
            if let destination = defaults.string(forKey: backupDestinationKey) { text += " · " + destination }
        }
        if let error = defaults.string(forKey: backupErrorKey) { text += " · " + error }
        guard let encoded = try? JSONSerialization.data(withJSONObject: [text]),
              let argument = String(data: encoded, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.setAutoBackupStatus && window.setAutoBackupStatus((" + argument + ")[0])", completionHandler: nil)
    }

    private func exportBackup() {
        guard presentedViewController == nil, view.window != nil else { return }
        webView.evaluateJavaScript("window.getExportJSON()") { [weak self] result, error in
            guard let self = self else { return }
            guard error == nil, let data = self.validatedJSON(result) else {
                self.showBackupResult(success: false, detail: "未取得有效账本，无法导出")
                return
            }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd-HHmmss"
            let file = directory.appendingPathComponent("记工资-备份-" + formatter.string(from: Date()) + ".json")
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
                try data.write(to: file, options: [.atomic])
            } catch {
                self.showBackupResult(success: false, detail: "导出文件写入失败")
                return
            }
            guard self.presentedViewController == nil else { try? FileManager.default.removeItem(at: directory); return }
            let activity = UIActivityViewController(activityItems: [file], applicationActivities: nil)
            activity.popoverPresentationController?.sourceView = self.view
            activity.popoverPresentationController?.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 1, height: 1)
            activity.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: directory) }
            self.present(activity, animated: true)
        }
    }

    // MARK: - 页面消息（设置页：选备份文件夹 / 立即备份）
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "backup", message.frameInfo.isMainFrame, message.webView === webView, let body = message.body as? String else { return }
        if body == "pickLocation" {
            presentBackupLocationPicker()
        } else if body == "backupNow" {
            writeBackup(showResult: true)
        } else if body == "exportBackup" {
            exportBackup()
        }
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
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if navigationAction.shouldPerformDownload && url.scheme == "blob" {
            decisionHandler(.download)
        } else if url.isFileURL, let page = Bundle.main.url(forResource: "App__UI_v7", withExtension: "html"),
                  url.standardizedFileURL.path == page.standardizedFileURL.path {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard let url = navigationResponse.response.url, url.isFileURL || url.scheme == "blob" else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let safeName = URL(fileURLWithPath: suggestedFilename).lastPathComponent
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + safeName)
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
