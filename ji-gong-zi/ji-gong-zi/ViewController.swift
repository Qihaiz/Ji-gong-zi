import UIKit
#if compiler(>=6.2)
import SwiftUI
import Combine
#endif
import WebKit

/// 单页应用：全屏 WKWebView 加载打包进 App 的 App__UI_v7.html。
/// 不联网、不登录、不推送；数据存在 WebView 的 localStorage 里，随 App 保留。
/// 自动备份：每次退到后台，把最新数据写一份到用户挑的地方（固定一个文件，每次盖掉重写）；
/// 没挑地方时先写到 App 自己的“文稿”文件夹（在“文件”App 里可见）。
/// 挑地方用系统“存文件”的办法（选文件夹那步在新系统上点不动），记住的是那个文件的书签。
class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler, UIDocumentPickerDelegate {
    private var webView: WKWebView!
    private var pendingDownloadURL: URL?
#if compiler(>=6.2)
    private var liquidBarController: UIViewController?
    private var liquidNavigationModel: AnyObject?
#endif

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
        view.backgroundColor = UIColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1)

        let config = WKWebViewConfiguration()
        // 默认网站数据仓库：localStorage 等数据随 App 持久保存，重启还在
        config.websiteDataStore = .default()
        // 设置页里“选备份文件夹 / 立即备份”按钮通过这个通道调原生
        config.userContentController.add(self, name: "backup")
#if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            config.userContentController.add(self, name: "liquidNavigation")
        }
#endif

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

    // MARK: - 页面加载完成：同步备份状态，第一次用时请用户挑备份位置
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pushBackupStatus()
#if compiler(>=6.2)
        if #available(iOS 26.0, *) { activateLiquidBar() }
#endif
        if backupFileURL() == nil && !UserDefaults.standard.bool(forKey: backupDeclinedKey) && !didPromptBackupLocation {
            didPromptBackupLocation = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self = self else { return }
                if self.backupFileURL() == nil && !UserDefaults.standard.bool(forKey: self.backupDeclinedKey) {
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
    private func writeBackup(showResult: Bool = false) {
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
        }
        // getBackupJSON 在页面里，和手动导出的备份格式一模一样，导入能直接认
        webView.evaluateJavaScript("window.getBackupJSON()") { [weak self] result, error in
            guard let self = self else { finish(); return }
            defer { finish() }
            guard error == nil, let json = result as? String, !json.isEmpty else {
                if showResult { self.showBackupResult(success: false, detail: "没拿到数据") }
                return
            }
            let file = self.backupFileURL()
            var didAccess = false
            if let file = file { didAccess = file.startAccessingSecurityScopedResource() }
            defer { if didAccess { file?.stopAccessingSecurityScopedResource() } }
            let dest: URL
            if let file = file {
                dest = file
            } else if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                dest = docs.appendingPathComponent(self.backupFileName)
            } else {
                if showResult { self.showBackupResult(success: false, detail: "找不到保存位置") }
                return
            }
            do {
                try Data(json.utf8).write(to: dest, options: [.atomic])
                UserDefaults.standard.set(Date(), forKey: self.lastBackupKey)
                self.pushBackupStatus()
                if showResult { self.showBackupResult(success: true, detail: self.describeDest(dest)) }
            } catch {
                if showResult { self.showBackupResult(success: false, detail: "写文件失败") }
            }
        }
    }

    /// 说清楚这次写到哪了，让用户在“文件”里能找到
    private func describeDest(_ dest: URL) -> String {
        if backupFileURL() != nil {
            return "你选的「" + dest.deletingLastPathComponent().lastPathComponent + "」"
        }
        return "App 文稿（文件 → 我的 iPhone → 记工资）"
    }

    /// “立即备份一次”点完，弹框说清楚结果
    private func showBackupResult(success: Bool, detail: String) {
        let alert = UIAlertController(
            title: success ? "已写好" : "没写上",
            message: success
                ? "备份在" + detail + "里，文件名：" + backupFileName
                : "原因：" + detail + "，下次退出再试一次",
            preferredStyle: .alert)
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
                return nil
            }
            return url
        } catch {
            return nil
        }
    }

    /// 请用户选备份位置：用系统“存文件”的办法（就是手动导出备份时那个存文件的界面）。
    /// 用户挑一个地方（比如 iCloud 里的“记工资”），系统会把第一份备份存到那儿；
    /// App 记住这个文件的位置，以后每次退出都直接盖掉重写，不用再挑。
    private func presentBackupLocationPicker() {
        webView.evaluateJavaScript("window.getBackupJSON()") { [weak self] result, error in
            guard let self = self else { return }
            guard error == nil, let json = result as? String, !json.isEmpty else { return }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(self.backupFileName)
            do {
                try Data(json.utf8).write(to: temp, options: [.atomic])
            } catch {
                return
            }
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
            UserDefaults.standard.set(Date(), forKey: lastBackupKey)
            pushBackupStatus()
            let alert = UIAlertController(title: "已选好位置", message: "以后每次退出，备份都会写到「" + folderName + "」里，文件名：" + backupFileName + "，每次覆盖。", preferredStyle: .alert)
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
        UserDefaults.standard.set(true, forKey: backupDeclinedKey)
        pushBackupStatus()
    }

    /// 把备份状态写回设置页（位置 + 上次备份时间）
    private func pushBackupStatus() {
        var text: String
        if let name = UserDefaults.standard.string(forKey: backupFolderNameKey), backupFileURL() != nil {
            text = "自动备份：已开启（" + name + "）"
        } else if UserDefaults.standard.bool(forKey: backupDeclinedKey) {
            text = "自动备份：没选位置，先存 App 里，点“选备份位置”可以改到 iCloud"
        } else {
            text = "自动备份：还没选备份位置"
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
#if compiler(>=6.2)
        if #available(iOS 26.0, *), message.name == "liquidNavigation" {
            guard message.frameInfo.isMainFrame,
                  let tab = message.body as? String,
                  tab.isEmpty || ["home", "cal", "settle"].contains(tab),
                  let model = liquidNavigationModel as? WageLiquidNavigation else { return }
            model.tab = tab
            return
        }
#endif
        guard message.name == "backup", let body = message.body as? String else { return }
        if body == "pickLocation" {
            presentBackupLocationPicker()
        } else if body == "backupNow" {
            writeBackup(showResult: true)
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

#if compiler(>=6.2)
@available(iOS 26.0, *)
private final class WageLiquidNavigation: ObservableObject {
    @Published var tab = "home"
}

@available(iOS 26.0, *)
private struct WageLiquidBar: View {
    @ObservedObject var navigation: WageLiquidNavigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let select: (String) -> Void

    @Namespace private var selection

    private func tab(_ key: String, _ title: String) -> some View {
        let selected = navigation.tab == key
        return Button { select(key) } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Color.purple : Color.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background {
                    if selected {
                        Capsule().fill(Color.purple.opacity(0.13))
                            .matchedGeometryEffect(id: "selection", in: selection)
                    }
                }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 9) {
                HStack(spacing: 1) {
                    tab("home", "值班")
                    tab("cal", "账本")
                    tab("settle", "发薪")
                }
                .padding(4)
                .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: navigation.tab)
                .glassEffect(.regular, in: Capsule())
                Button { select("add") } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus").font(.system(size: 15, weight: .semibold))
                        Text("记一笔").font(.subheadline.weight(.semibold)).lineLimit(1)
                    }
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 12)
                    .frame(height: 52)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("记一笔")
                .glassEffect(.regular.tint(Color.purple.opacity(0.14)).interactive(), in: Capsule())
            }
            .padding(.horizontal, 16)
        }
    }
}

@available(iOS 26.0, *)
extension ViewController {
    private func activateLiquidBar() {
        // Do not cover the web navigation until the page confirms the fallback controls exist.
        let bridge = """
        (() => {
            const nav = document.querySelector("nav.tabbar");
            if (!nav || !document.getElementById("tab-add") ||
                !window.webkit?.messageHandlers?.liquidNavigation) return false;
            const send = () => {
                const selected = nav.querySelector(".tab.on");
                window.webkit.messageHandlers.liquidNavigation.postMessage(selected?.dataset.view || "");
            };
            if (!nav.wageNativeObserver) {
                const observer = new MutationObserver(send);
                observer.observe(nav, {subtree:true, attributes:true, attributeFilter:["class"]});
                nav.wageNativeObserver = observer;
            }
            send();
            return true;
        })()
        """
        webView.evaluateJavaScript(bridge) { [weak self] result, _ in
            guard let self = self, result as? Bool == true else { return }
            if self.liquidBarController == nil {
                let model = WageLiquidNavigation()
                self.liquidNavigationModel = model
                let bar = WageLiquidBar(navigation: model) { [weak self] key in
                    guard let self = self else { return }
                    let action: String
                    switch key {
                    case "add": action = "document.getElementById('tab-add')?.click()"
                    case "home", "cal", "settle":
                        action = "document.querySelector(\".tab[data-view='\(key)']\")?.click()"
                    default: return
                    }
                    self.webView.evaluateJavaScript(action, completionHandler: nil)
                }
                let host = UIHostingController(rootView: bar)
                self.addChild(host)
                host.view.backgroundColor = .clear
                host.view.translatesAutoresizingMaskIntoConstraints = false
                self.view.addSubview(host.view)
                let fit = host.view.widthAnchor.constraint(equalTo: self.view.widthAnchor, constant: -4)
                fit.priority = .defaultHigh
                NSLayoutConstraint.activate([
                    host.view.centerXAnchor.constraint(equalTo: self.view.centerXAnchor),
                    fit,
                    host.view.widthAnchor.constraint(lessThanOrEqualToConstant: 600),
                    host.view.heightAnchor.constraint(equalToConstant: 53),
                    host.view.topAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.topAnchor, constant: 57),
                ])
                host.didMove(toParent: self)
                self.liquidBarController = host
            }
            self.webView.evaluateJavaScript("document.documentElement.classList.add('native-liquid-glass')", completionHandler: nil)
        }
    }
}
#endif
