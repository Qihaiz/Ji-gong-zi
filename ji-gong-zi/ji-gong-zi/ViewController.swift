import UIKit
import WebKit
import UniformTypeIdentifiers

/// 单页应用：全屏 WKWebView 加载打包进 App 的 App__UI_v7.html。
/// 不联网、不登录、不推送；数据存在 WebView 的 localStorage 里，随 App 保留。
/// 自动备份：每次退到后台，把最新数据写一份到用户挑的文件夹里（固定一个文件，每次盖掉重写）；
/// 没挑文件夹时先写到 App 自己的“文稿”文件夹（在“文件”App 里可见）。
class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler, UIDocumentPickerDelegate {
    private var webView: WKWebView!
    private var pendingDownloadURL: URL?

    // MARK: - 自动备份
    private let backupFileName = "记工资-自动备份.json"
    private let backupBookmarkKey = "autoBackupFolderBookmark"
    private let backupFolderNameKey = "autoBackupFolderName"
    private let backupDeclinedKey = "autoBackupFolderDeclined"
    private let lastBackupKey = "autoBackupLastDate"

    override func viewDidLoad() {
        super.viewDidLoad()
        // 页面深色底（#0a0b0e），启动瞬间不闪白
        view.backgroundColor = UIColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1)

        let config = WKWebViewConfiguration()
        // 默认网站数据仓库：localStorage 等数据随 App 持久保存，重启还在
        config.websiteDataStore = .default()
        // 设置页里“选备份文件夹 / 立即备份”按钮通过这个通道调原生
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
        // 退到后台时写一份备份（用户随后在后台把它划掉也不怕，退后台那一刻已经写好了）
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

    // MARK: - 页面加载完成：同步备份状态，第一次用时请用户挑备份文件夹
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pushBackupStatus()
        if backupFolderURL() == nil && !UserDefaults.standard.bool(forKey: backupDeclinedKey) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self = self else { return }
                if self.backupFolderURL() == nil && !UserDefaults.standard.bool(forKey: self.backupDeclinedKey) {
                    self.presentBackupFolderPicker()
                }
            }
        }
    }

    // MARK: - 自动备份

    @objc private func appDidEnterBackground() {
        writeBackup()
    }

    /// 把最新数据写到备份文件。固定一个文件名，有旧的就盖掉，不会每天多一个文件。
    private func writeBackup(completion: (() -> Void)? = nil) {
        // 向系统多要一点后台时间，保证写完再被停掉（用户立刻划掉也不怕）
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "auto-backup") {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
        let finish = {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
            completion?()
        }
        // getBackupJSON 在页面里，和手动导出的备份格式一模一样，导入能直接认
        webView.evaluateJavaScript("window.getBackupJSON()") { [weak self] result, error in
            guard let self = self else { finish(); return }
            defer { finish() }
            guard error == nil, let json = result as? String, !json.isEmpty else { return }
            let folder = self.backupFolderURL()
            var didAccess = false
            if let folder = folder { didAccess = folder.startAccessingSecurityScopedResource() }
            defer { if didAccess { folder?.stopAccessingSecurityScopedResource() } }
            let dest: URL
            if let folder = folder {
                dest = folder.appendingPathComponent(self.backupFileName)
            } else if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                dest = docs.appendingPathComponent(self.backupFileName)
            } else {
                return
            }
            do {
                try Data(json.utf8).write(to: dest, options: [.atomic])
                UserDefaults.standard.set(Date(), forKey: self.lastBackupKey)
                self.pushBackupStatus()
            } catch {
                // 写失败就跳过，下次退出再写
            }
        }
    }

    /// 读出用户挑过的备份文件夹（没有挑过返回 nil）
    private func backupFolderURL() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: backupBookmarkKey) else { return nil }
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            if stale {
                // 文件夹被移动/改名后书签失效，丢掉它，下次打开再请用户挑一次
                UserDefaults.standard.removeObject(forKey: backupBookmarkKey)
                UserDefaults.standard.removeObject(forKey: backupFolderNameKey)
                return nil
            }
            return url
        } catch {
            return nil
        }
    }

    private func presentBackupFolderPicker() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.folder])
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        let gotAccess = url.startAccessingSecurityScopedResource()
        defer { if gotAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            // iOS 上选文件器给的 URL 本身就带访问权限，书签不用加 withSecurityScope（那是 macOS 才有的）
            let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: backupBookmarkKey)
            UserDefaults.standard.set(url.lastPathComponent, forKey: backupFolderNameKey)
            UserDefaults.standard.set(false, forKey: backupDeclinedKey)
            pushBackupStatus()
            // 挑完马上写一份，用户立刻就能在文件夹里看到
            writeBackup()
        } catch {
            // 存书签失败：保持现状，下次打开再问
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        UserDefaults.standard.set(true, forKey: backupDeclinedKey)
        pushBackupStatus()
    }

    /// 把备份状态写回设置页（文件夹名 + 上次备份时间）
    private func pushBackupStatus() {
        var text: String
        if let name = UserDefaults.standard.string(forKey: backupFolderNameKey), backupFolderURL() != nil {
            text = "自动备份：已开启（" + name + "）"
        } else if UserDefaults.standard.bool(forKey: backupDeclinedKey) {
            text = "自动备份：没选文件夹，先存 App 里，点“选备份文件夹”可以改到 iCloud"
        } else {
            text = "自动备份：还没选备份文件夹"
        }
        if let last = UserDefaults.standard.object(forKey: lastBackupKey) as? Date {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "M月d日 HH:mm"
            text += " · 上次备份 " + f.string(from: last)
        }
        let esc = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        webView.evaluateJavaScript("window.setAutoBackupStatus && window.setAutoBackupStatus(\"" + esc + "\")", completionHandler: nil)
    }

    // MARK: - 页面消息（设置页：选备份文件夹 / 立即备份）
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "backup", let body = message.body as? String else { return }
        if body == "pickFolder" {
            presentBackupFolderPicker()
        } else if body == "backupNow" {
            writeBackup()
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
