import UIKit
import WebKit
import UniformTypeIdentifiers

/// 单页应用：全屏 WKWebView 加载打包进 App 的 App__UI_v7.html。
/// 不联网、不登录、不推送；数据存在 WebView 的 localStorage 里，随 App 保留。
/// 自动备份始终优先写 App 文稿；外部位置采用文件级授权，不再依赖文件夹选择器。
class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler, UIDocumentPickerDelegate {
    private var webView: WKWebView!
    private var pendingDownloadURL: URL?

    // MARK: - 自动备份
    private let backupFileName = "记工资-自动备份.json"
    private let backupBookmarkKey = "autoBackupFileBookmark"
    private let backupFolderNameKey = "autoBackupFolderName"
    private let lastBackupKey = "autoBackupLastDate"
    private let backupDestinationKey = "autoBackupLastDestination"
    private let backupErrorKey = "autoBackupLastError"
    private let backupQueue = DispatchQueue(label: "com.ktv.wage.backup", qos: .utility)
    private var backupInProgress = false
    private var backupAgain = false
    private var pendingBackup: DispatchWorkItem?
    private var pickerInProgress = false
    private var pickerDirectory: URL?
    private var creatingBackup = false

    private enum BackupFailure: LocalizedError {
        case noData, wrongFile, noAccess, stale, noWrite, noLocalDirectory, emptyOverwrite, previousRecordsMissing, selectionCount, ledgerState(String)
        var errorDescription: String? {
            switch self {
            case .noData: return "未取得已保存的有效账本"
            case .wrongFile: return "请选择记工资-自动备份.json，而不是手动备份或其他文件"
            case .noAccess: return "未取得文件访问权限，请重新选择该文件"
            case .stale: return "外部文件授权失效，请重新选择"
            case .noWrite: return "文件服务未完成写入"
            case .noLocalDirectory: return "找不到 App 文稿目录"
            case .emptyOverwrite: return "当前账本没有记录。请先导入旧备份或记录工资，旧备份不会被覆盖。"
            case .previousRecordsMissing: return "选中的备份包含本机没有的记录。请先导入旧备份，或新建独立备份文件。原文件没有改动。"
            case .selectionCount: return "只需选中一个自动备份 JSON，再点打开。"
            case .ledgerState(let reason): return reason
            }
        }
    }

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

    // MARK: - 自动备份（默认静默，不在启动时打断用户）
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pushBackupStatus()
    }

    @objc private func appDidEnterBackground() {
        pendingBackup?.cancel()
        pendingBackup = nil
        writeBackup()
    }

    private func scheduleBackupAfterSave() {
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
    private func prepareBackup(allowEmpty: Bool = false, completion: @escaping (Result<(Data, Bool), Error>) -> Void) {
        webView.evaluateJavaScript("window.getBackupPreparation()") { result, error in
            do {
                if let error = error { throw error }
                guard let json = result as? String,
                      let root = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                      let state = root["state"] as? String else { throw BackupFailure.noData }
                switch state {
                case "ready", "empty":
                    let empty = state == "empty"
                    if empty && !allowEmpty { throw BackupFailure.emptyOverwrite }
                    completion(.success((try Self.validatedBackup(root["json"], allowEmpty: allowEmpty), empty)))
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

    nonisolated private static func isInsideSandbox(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path + "/")
    }

    // 使用协调写入，写完立即刷新书签（原子替换可能改变文件标识）。
    nonisolated private static func writeExternal(_ data: Data, bookmark: Data, local: URL?) throws -> (URL, Data) {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale else { throw BackupFailure.stale }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard access || isInsideSandbox(url) else { throw BackupFailure.noAccess }
        if let local = local, local.standardizedFileURL == url.standardizedFileURL {
            return (url, try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil))
        }
        var coordinationError: NSError?
        var writeError: Error?
        var written = false
        var updatedBookmark: Data?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { target in
            do {
                try data.write(to: target, options: [.atomic])
                written = true
                updatedBookmark = try? target.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            } catch { writeError = error }
        }
        if let error = coordinationError { throw error }
        if let error = writeError { throw error }
        guard written else { throw BackupFailure.noWrite }
        // If refresh fails, retain the previously valid bookmark and verify on the next write.
        return (url, updatedBookmark ?? bookmark)
    }

    private func writeBackup(showResult: Bool = false) {
        if backupInProgress {
            backupAgain = true
            if showResult { showBackupResult(success: false, detail: "正在备份，已安排下一次写入。") }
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
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "wage-backup") { finishBackground() }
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
            do {
                data = try result.get().0
            } catch {
                self.recordBackup(destination: nil, error: error.localizedDescription)
                if showResult { self.showBackupResult(success: false, detail: error.localizedDescription + "。旧备份保留。") }
                finish()
                return
            }
            let defaults = UserDefaults.standard
            let bookmark = defaults.data(forKey: self.backupBookmarkKey)
            let name = self.backupFileName
            self.backupQueue.async { [weak self] in
                let local = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent(name)
                var localWritten = false
                var localError: String?
                do {
                    guard let local = local else { throw BackupFailure.noLocalDirectory }
                    try data.write(to: local, options: [.atomic])
                    localWritten = true
                } catch { localError = error.localizedDescription }
                var external: (URL, Data)?
                var externalError: String?
                if let bookmark = bookmark {
                    do {
                        external = try Self.writeExternal(data, bookmark: bookmark, local: localWritten ? local : nil)
                    } catch { externalError = error.localizedDescription }
                }
                DispatchQueue.main.async {
                    defer { finish() }
                    guard let self = self else { return }
                    // 本轮只更新同一份授权，不能覆盖用户刚换的新位置。
                    let sameTarget = defaults.data(forKey: self.backupBookmarkKey) == bookmark
                    var destination = localWritten ? "App 文稿/" + name : nil
                    var problems = [String]()
                    if let localError = localError { problems.append("本地备份失败：" + localError) }
                    if let external = external, sameTarget {
                        defaults.set(external.1, forKey: self.backupBookmarkKey)
                        defaults.set(external.0.deletingLastPathComponent().lastPathComponent, forKey: self.backupFolderNameKey)
                        destination = "「" + external.0.deletingLastPathComponent().lastPathComponent + "」/" + external.0.lastPathComponent
                    } else if let externalError = externalError, sameTarget {
                        problems.append("外部备份失败：" + externalError)
                    }
                    let problem = problems.isEmpty ? nil : problems.joined(separator: "；")
                    self.recordBackup(destination: destination, error: problem)
                    if showResult {
                        let detail = [destination.map { "已写入：" + $0 }, problem].compactMap { $0 }.joined(separator: "\n")
                        self.showBackupResult(success: destination != nil && problem == nil, detail: detail.isEmpty ? "未完成写入，旧备份保留。" : detail)
                    }
                }
            }
        }
    }

    private func recordBackup(destination: String?, error: String?) {
        let defaults = UserDefaults.standard
        if let destination = destination {
            defaults.set(Date(), forKey: lastBackupKey)
            defaults.set(destination, forKey: backupDestinationKey)
        }
        if let error = error { defaults.set(error, forKey: backupErrorKey) }
        else { defaults.removeObject(forKey: backupErrorKey) }
        pushBackupStatus()
    }

    private func showBackupResult(success: Bool, detail: String) {
        guard view.window != nil, presentedViewController == nil, UIApplication.shared.applicationState == .active else { return }
        let alert = UIAlertController(title: success ? "备份已保存" : "备份提示", message: detail, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    // 不进入 .folder 选择器。已有文件使用 open-in-place；新文件使用 move（不是 copy）。
    private func presentBackupLocationPicker() {
        guard !pickerInProgress, !backupInProgress, presentedViewController == nil, view.window != nil else {
            showBackupResult(success: false, detail: "正在处理备份，请稍后再试。")
            return
        }
        let alert = UIAlertController(title: "选择自动备份文件", message: "已有自动备份时可选中一个 JSON，再点打开。也可以新建独立文件（不会覆盖旧文件）。若系统无法授权，仍可手动导出到 iCloud。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "选择已有备份文件", style: .default) { [weak self] _ in
            DispatchQueue.main.async { self?.openExistingBackupPicker() }
        })
        alert.addAction(UIAlertAction(title: "新建备份文件", style: .default) { [weak self] _ in
            DispatchQueue.main.async { self?.createBackupPicker() }
        })
        if UserDefaults.standard.data(forKey: backupBookmarkKey) != nil {
            alert.addAction(UIAlertAction(title: "仅存 App 文稿", style: .default) { [weak self] _ in
                guard let self = self else { return }
                UserDefaults.standard.removeObject(forKey: self.backupBookmarkKey)
                UserDefaults.standard.removeObject(forKey: self.backupFolderNameKey)
                self.recordBackup(destination: nil, error: nil)
                self.writeBackup()
            })
        }
        alert.addAction(UIAlertAction(title: "手动存到文件", style: .default) { [weak self] _ in
            DispatchQueue.main.async { self?.exportBackup() }
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func openExistingBackupPicker() {
        guard !pickerInProgress, view.window != nil else { return }
        creatingBackup = false
        pickerInProgress = true
        recordBackup(destination: nil, error: "请在文件选择器中选中一个 JSON，再点打开。")
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.json], asCopy: false)
        // Explicit selection mode gives the user a visible Open action rather than relying on single-tap dismissal.
        picker.allowsMultipleSelection = true
        picker.delegate = self
        presentPicker(picker)
    }

    private func createBackupPicker() {
        guard !pickerInProgress, view.window != nil else { return }
        creatingBackup = true
        pickerInProgress = true
        prepareBackup(allowEmpty: true) { [weak self] result in
            guard let self = self else { return }
            do {
                let (data, _) = try result.get()
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                self.pickerDirectory = directory
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let suffix = String(UUID().uuidString.prefix(8))
                let temp = directory.appendingPathComponent("记工资-自动备份-" + suffix + ".json")
                try data.write(to: temp, options: [.atomic])
                let picker = UIDocumentPickerViewController(forExporting: [temp], asCopy: false)
                picker.delegate = self
                self.presentPicker(picker)
            } catch {
                self.finishPicker()
                self.recordBackup(destination: nil, error: error.localizedDescription)
                self.showBackupResult(success: false, detail: error.localizedDescription)
            }
        }
    }

    // UIAlertController 可能仍在退出动画中；等它退出再展示文件选择器。
    private func presentPicker(_ picker: UIDocumentPickerViewController, attempts: Int = 0) {
        guard view.window != nil, UIApplication.shared.applicationState == .active else {
            finishPicker()
            return
        }
        if presentedViewController != nil {
            if attempts < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.presentPicker(picker, attempts: attempts + 1)
                }
            } else {
                finishPicker()
                recordBackup(destination: nil, error: "文件选择器未能打开，请重试")
            }
            return
        }
        present(picker, animated: true)
    }

    private func finishPicker() {
        if let directory = pickerDirectory { try? FileManager.default.removeItem(at: directory) }
        pickerDirectory = nil
        pickerInProgress = false
        creatingBackup = false
    }

    // Compare existing backup keys before binding a destination. A reinstall with an empty or
    // partially restored ledger must never silently replace a more complete older backup.
    nonisolated private static func checkExisting(_ url: URL, current: Data) throws {
        var coordinationError: NSError?
        var readError: Error?
        var valid = false
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { target in
            do {
                let contents = try Data(contentsOf: target)
                guard let old = try JSONSerialization.jsonObject(with: contents) as? [String: Any],
                      let saved = try JSONSerialization.jsonObject(with: current) as? [String: Any],
                      old["v"] == nil || (old["v"] as? Int == 1) || (old["v"] as? String == "1"),
                      let oldRecords = old["records"] as? [String: Any],
                      let newRecords = saved["records"] as? [String: Any],
                      let newAttendance = saved["attendance"] as? [String: Any] else { throw BackupFailure.wrongFile }
                if let value = old["attendance"], !(value is NSNull), !(value is [String: Any]) { throw BackupFailure.wrongFile }
                let oldAttendance = old["attendance"] as? [String: Any] ?? [:]
                guard Set(oldRecords.keys).isSubset(of: Set(newRecords.keys)),
                      Set(oldAttendance.keys).isSubset(of: Set(newAttendance.keys)) else {
                    throw BackupFailure.previousRecordsMissing
                }
                valid = true
            } catch { readError = error }
        }
        if let error = coordinationError { throw error }
        if let error = readError { throw error }
        guard valid else { throw BackupFailure.wrongFile }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard pickerInProgress else { return }
        guard urls.count == 1, let url = urls.first else {
            finishPicker()
            recordBackup(destination: nil, error: BackupFailure.selectionCount.localizedDescription)
            return
        }
        let wasCreating = creatingBackup
        guard url.pathExtension.lowercased() == "json",
              url.deletingPathExtension().lastPathComponent.hasPrefix("记工资-自动备份") else {
            finishPicker()
            recordBackup(destination: nil, error: BackupFailure.wrongFile.localizedDescription)
            return
        }
        let access = url.startAccessingSecurityScopedResource()
        guard access || Self.isInsideSandbox(url) else {
            finishPicker()
            recordBackup(destination: nil, error: BackupFailure.noAccess.localizedDescription)
            return
        }
        prepareBackup(allowEmpty: wasCreating) { [weak self] result in
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let self = self else { return }
            defer { self.finishPicker() }
            do {
                let (current, empty) = try result.get()
                if !wasCreating { try Self.checkExisting(url, current: current) }
                let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                var stale = false
                let resolved = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
                guard !stale else { throw BackupFailure.stale }
                let resolvedAccess = resolved.startAccessingSecurityScopedResource()
                defer { if resolvedAccess { resolved.stopAccessingSecurityScopedResource() } }
                guard resolvedAccess || Self.isInsideSandbox(resolved) else { throw BackupFailure.noAccess }
                UserDefaults.standard.set(bookmark, forKey: self.backupBookmarkKey)
                UserDefaults.standard.set(url.deletingLastPathComponent().lastPathComponent, forKey: self.backupFolderNameKey)
                UserDefaults.standard.removeObject(forKey: self.backupErrorKey)
                self.pushBackupStatus()
                if empty {
                    self.recordBackup(destination: nil, error: "新备份文件已选定，等待首次有效工资记录；原备份保留。")
                } else {
                    self.writeBackup()
                }
            } catch {
                self.recordBackup(destination: nil, error: "未设置外部备份：" + error.localizedDescription)
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finishPicker()
        recordBackup(destination: nil, error: "已取消选择，原备份位置不变。")
    }

    private func pushBackupStatus() {
        let defaults = UserDefaults.standard
        var text = "自动备份：App 文稿"
        if defaults.data(forKey: backupBookmarkKey) != nil {
            text += " + " + (defaults.string(forKey: backupFolderNameKey) ?? "已选外部文件")
        } else {
            text += "（可在此选择 iCloud 文件）"
        }
        if let last = defaults.object(forKey: lastBackupKey) as? Date {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "M月d日 HH:mm"
            text += " · 上次成功 " + f.string(from: last)
            if let destination = defaults.string(forKey: backupDestinationKey) { text += " · " + destination }
        }
        if let error = defaults.string(forKey: backupErrorKey) { text += " · " + error }
        guard let encoded = try? JSONSerialization.data(withJSONObject: [text]),
              let argument = String(data: encoded, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.setAutoBackupStatus && window.setAutoBackupStatus((" + argument + ")[0])", completionHandler: nil)
    }

    // Manual export uses a unique temporary file and the native share sheet.
    // It works independently of security-scoped persistent access.
    private func exportBackup(attempts: Int = 0) {
        guard view.window != nil, !pickerInProgress else { return }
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
        if body == "pickLocation" { presentBackupLocationPicker() }
        else if body == "backupNow" { writeBackup(showResult: true) }
        else if body == "exportBackup" { exportBackup() }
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
