import UIKit
import WebKit
import UniformTypeIdentifiers

/// 单页应用：全屏 WKWebView 加载打包进 App 的 App__UI_v7.html。
/// 不联网、不登录、不推送；数据存在 WebView 的 localStorage 里，随 App 保留。
/// 自动备份优先写 App 文稿；支持用户授权的目录或已有文件。
class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler, UIDocumentPickerDelegate {
    private var webView: WKWebView!
    private var pendingDownloadURL: URL?

    // MARK: - 自动备份
    private let backupFileName = "记工资-自动备份.json"
    private let backupBookmarkKey = "autoBackupFileBookmark"
    private let backupKindKey = "autoBackupTargetKind"
    private let externalNameKey = "autoBackupExternalFileName"
    private let localSuccessKey = "autoBackupLastLocalDate"
    private let externalSuccessKey = "autoBackupLastExternalDate"
    private let configurationErrorKey = "autoBackupConfigurationError"
    private var choosingDirectory = false
    private let backupFolderNameKey = "autoBackupFolderName"
    private let lastBackupKey = "autoBackupLastDate"
    private let backupDestinationKey = "autoBackupLastDestination"
    private let backupErrorKey = "autoBackupLastError"
    private let backupQueue = DispatchQueue(label: "com.ktv.wage.backup", qos: .utility)
    private var backupInProgress = false
    private var backupAgain = false
    private var pendingBackup: DispatchWorkItem?
    private var pickerInProgress = false

    private enum BackupFailure: LocalizedError {
        case noData, wrongFile, noAccess, stale, noWrite, noLocalDirectory, emptyOverwrite, previousRecordsMissing, selectionCount, ledgerState(String), stage(String, Error)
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
            case .stage(let stage, let error):
                let e = error as NSError
                return stage + "：" + e.localizedDescription + "（" + e.domain + "/" + String(e.code) + "）"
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
        scheduleBackupAfterSave()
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
    nonisolated private static func writeExternal(_ data: Data, bookmark: Data, directory: Bool, name: String, local: URL?, createNew: Bool = false) throws -> (URL, Data) {
        var stale = false
        let scope: URL
        do { scope = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) }
        catch { throw BackupFailure.stage("解析授权书签", error) }
        guard !stale else { throw BackupFailure.stale }
        let access = scope.startAccessingSecurityScopedResource()
        defer { if access { scope.stopAccessingSecurityScopedResource() } }
        guard access || isInsideSandbox(scope) else { throw BackupFailure.stage("恢复文件访问权限", BackupFailure.noAccess) }
        guard !directory || (name == (name as NSString).lastPathComponent && name.hasPrefix("记工资-自动备份") && name.hasSuffix(".json")) else { throw BackupFailure.wrongFile }
        let url = directory ? scope.appendingPathComponent(name) : scope
        if !createNew, let local = local, local.standardizedFileURL == url.standardizedFileURL {
            return (url, bookmark)
        }
        var coordinationError: NSError?
        var writeError: Error?
        var written = false
        var updatedBookmark: Data?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: createNew ? [] : .forReplacing, error: &coordinationError) { target in
            do {
                try data.write(to: target, options: createNew ? [.withoutOverwriting] : [.atomic])
                guard try Data(contentsOf: target) == data else { throw BackupFailure.noWrite }
                written = true
                if !directory { updatedBookmark = try? target.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) }
            } catch { writeError = error }
        }
        if let error = coordinationError { throw BackupFailure.stage("协调外部写入", error) }
        if let error = writeError { throw BackupFailure.stage("写入外部文件", error) }
        guard written else { throw BackupFailure.noWrite }
        // If refresh fails, retain the previously valid bookmark and verify on the next write.
        return (url, updatedBookmark ?? bookmark)
    }

    private func writeBackup(showResult: Bool = false) {
        if pickerInProgress {
            backupAgain = true
            return
        }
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
            let directory = defaults.string(forKey: self.backupKindKey) == "directory"
            let name = self.backupFileName
            let externalName = defaults.string(forKey: self.externalNameKey) ?? name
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
                        external = try Self.writeExternal(data, bookmark: bookmark, directory: directory, name: externalName, local: localWritten ? local : nil)
                    } catch { externalError = error.localizedDescription }
                }
                DispatchQueue.main.async {
                    defer { finish() }
                    guard let self = self else { return }
                    // 本轮只更新同一份授权，不能覆盖用户刚换的新位置。
                    let sameTarget = defaults.data(forKey: self.backupBookmarkKey) == bookmark && (defaults.string(forKey: self.backupKindKey) == "directory") == directory
                    if localWritten { defaults.set(Date(), forKey: self.localSuccessKey) }
                    var destination = localWritten ? "App 文稿/" + name : nil
                    var problems = [String]()
                    if let localError = localError { problems.append("本地备份失败：" + localError) }
                    if let external = external, sameTarget {
                        defaults.set(Date(), forKey: self.externalSuccessKey)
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
        let alert = UIAlertController(title: "自动备份位置", message: "选择 iCloud Drive 文件夹，App 会新建并持续更新一个备份文件，保留原有文件。也可尝试授权已有的自动备份 JSON；此方式会更新所选文件。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "选择备份文件夹", style: .default) { [weak self] _ in
            DispatchQueue.main.async { self?.openBackupPicker(directory: true) }
        })
        alert.addAction(UIAlertAction(title: "选择已有备份文件", style: .default) { [weak self] _ in
            DispatchQueue.main.async { self?.openBackupPicker(directory: false) }
        })
        if UserDefaults.standard.data(forKey: backupBookmarkKey) != nil {
            alert.addAction(UIAlertAction(title: "仅存 App 文稿", style: .default) { [weak self] _ in
                guard let self = self else { return }
                UserDefaults.standard.removeObject(forKey: self.backupBookmarkKey)
                UserDefaults.standard.removeObject(forKey: self.backupKindKey)
                UserDefaults.standard.removeObject(forKey: self.backupFolderNameKey)
                UserDefaults.standard.removeObject(forKey: self.externalNameKey)
                UserDefaults.standard.removeObject(forKey: self.externalSuccessKey)
                UserDefaults.standard.removeObject(forKey: self.configurationErrorKey)
                self.recordBackup(destination: nil, error: nil)
                self.writeBackup()
            })
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func openBackupPicker(directory: Bool) {
        guard !pickerInProgress, view.window != nil else { return }
        pendingBackup?.cancel()
        pendingBackup = nil
        choosingDirectory = directory
        pickerInProgress = true
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: directory ? [.folder] : [.json], asCopy: false)
        picker.allowsMultipleSelection = !directory
        picker.delegate = self
        recordConfigurationError(directory ? "等待选择文件夹并点击打开" : "等待选中一个 JSON 并点击打开")
        presentPicker(picker)
    }

    // UIAlertController 可能仍在退出动画中；等它退出再展示文件选择器。
    private func presentPicker(_ picker: UIDocumentPickerViewController, attempts: Int = 0) {
        guard view.window != nil, UIApplication.shared.applicationState == .active else {
            finishPicker()
            recordConfigurationError("App 未处于前台，无法显示文件选择器")
            return
        }
        if presentedViewController != nil {
            if attempts < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.presentPicker(picker, attempts: attempts + 1)
                }
            } else {
                finishPicker()
                recordConfigurationError("文件选择器未能打开，请重试")
            }
            return
        }
        present(picker, animated: true)
    }

    private func finishPicker() {
        pickerInProgress = false
        choosingDirectory = false
        if backupAgain {
            backupAgain = false
            scheduleBackupAfterSave()
        }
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
            recordConfigurationError("系统没有返回唯一的备份位置，请重试。")
            return
        }
        let directory = choosingDirectory
        guard directory || (url.pathExtension.lowercased() == "json" &&
              url.deletingPathExtension().lastPathComponent.hasPrefix("记工资-自动备份")) else {
            finishPicker()
            recordConfigurationError(BackupFailure.wrongFile.localizedDescription)
            return
        }
        let access = url.startAccessingSecurityScopedResource()
        guard access || Self.isInsideSandbox(url) else {
            finishPicker()
            recordConfigurationError("获取系统授权：" + BackupFailure.noAccess.localizedDescription)
            return
        }
        prepareBackup(allowEmpty: directory) { [weak self] result in
            guard let self = self else { if access { url.stopAccessingSecurityScopedResource() }; return }
            let current: Data
            let emptyLedger: Bool
            do { (current, emptyLedger) = try result.get() }
            catch {
                if access { url.stopAccessingSecurityScopedResource() }
                self.finishPicker()
                self.recordConfigurationError(error.localizedDescription)
                return
            }
            let fixedName = self.backupFileName
            self.backupQueue.async { [weak self] in
                var stage = "读取授权位置"
                var originalAccess = access
                var name = url.lastPathComponent
                let outcome: Result<(URL, Data), Error>
                defer { if originalAccess { url.stopAccessingSecurityScopedResource() } }
                do {
                    if directory {
                        // Never overwrite a pre-existing backup when configuring a new folder.
                        // Check names under the original security scope. The final creation is
                        // exclusive, so a concurrently created file is protected as well.
                        var coordError: NSError?
                        var readError: Error?
                        var names: Set<String>?
                        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordError) { folder in
                            do { names = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) }
                            catch { readError = error }
                        }
                        if let error = coordError { throw error }
                        if let error = readError { throw error }
                        guard let names = names else { throw BackupFailure.noAccess }
                        name = names.contains(fixedName) ? "记工资-自动备份-" + String(UUID().uuidString.prefix(8)) + ".json" : fixedName
                    } else {
                        stage = "读取并校验已有备份"
                        try Self.checkExisting(url, current: current)
                    }
                    stage = "保存授权书签"
                    let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                    // Release the picker grant before testing the persisted bookmark, so a
                    // successful write isn't falsely attributed to the original transient grant.
                    if originalAccess { url.stopAccessingSecurityScopedResource(); originalAccess = false }
                    stage = "首次外部写入"
                    outcome = .success(try Self.writeExternal(current, bookmark: bookmark, directory: directory, name: name, local: nil, createNew: directory))
                } catch {
                    outcome = .failure(BackupFailure.stage(stage, error))
                }
                let targetName = name
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.finishPicker()
                    switch outcome {
                    case .success(let pair):
                        let defaults = UserDefaults.standard
                        defaults.set(pair.1, forKey: self.backupBookmarkKey)
                        defaults.set(directory ? "directory" : "file", forKey: self.backupKindKey)
                        defaults.set(targetName, forKey: self.externalNameKey)
                        defaults.set(pair.0.deletingLastPathComponent().lastPathComponent, forKey: self.backupFolderNameKey)
                        defaults.set(Date(), forKey: self.externalSuccessKey)
                        defaults.removeObject(forKey: self.configurationErrorKey)
                        self.recordBackup(destination: "「" + pair.0.deletingLastPathComponent().lastPathComponent + "」/" + pair.0.lastPathComponent, error: nil)
                        if !emptyLedger { self.scheduleBackupAfterSave() }
                    case .failure(let error):
                        // Leave any previously configured target untouched.
                        self.recordConfigurationError("未设置新位置：" + error.localizedDescription)
                    }
                }
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finishPicker()
        recordConfigurationError("已取消选择，原备份位置不变。")
    }

    private func recordConfigurationError(_ text: String) {
        UserDefaults.standard.set(text, forKey: configurationErrorKey)
        pushBackupStatus()
    }

    private func pushBackupStatus() {
        let defaults = UserDefaults.standard
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        let localDate = defaults.object(forKey: localSuccessKey) as? Date
        var text = "本地备份：App 文稿" + (localDate.map { " · " + f.string(from: $0) } ?? " · 尚未验证")
        if defaults.data(forKey: backupBookmarkKey) != nil {
            let folder = defaults.string(forKey: backupFolderNameKey) ?? "已选位置"
            let name = defaults.string(forKey: externalNameKey) ?? backupFileName
            let date = defaults.object(forKey: externalSuccessKey) as? Date
            text += "\n外部备份：「" + folder + "」/" + name + (date.map { " · " + f.string(from: $0) } ?? " · 尚未验证")
        } else {
            text += "\n外部备份：未开启"
        }
        if let error = defaults.string(forKey: backupErrorKey) { text += "\n备份提示：" + error }
        if let error = defaults.string(forKey: configurationErrorKey) { text += "\n位置提示：" + error }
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
