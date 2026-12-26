import AppKit
import SwiftUI
import SafarierCore
import SafarierNetwork
import SafarierWebKit

enum RunState {
    case stopped
    /// 已经起了 Runner 进程，还没拿到 profile 锁。
    case starting
    case running
}

enum ProxyBinding {
    case direct
    case container(String)
    case proxy(ProxySettings)
    /// proxyID 指向的代理已经被删除。
    case missing(UUID)
}

/// 图形管理器的状态。数据都在 SafarierWorkspace 的 JSON 里，这里只是读进来的副本；
@MainActor
final class ManagerModel: ObservableObject {
    enum ProxyTestState: Equatable {
        case queued
        case running
        case success(ProxyConnectionResult)
        case failure(String)
    }

    enum Selection: Hashable {
        case profile(UUID)
        case proxy(UUID)
    }

    enum Sheet: Identifiable {
        case newProfile
        case newProxy
        case editProxy(ProxySettings)
        case importCookies(Profile)

        var id: String {
            switch self {
            case .newProfile: return "new-profile"
            case .newProxy: return "new-proxy"
            case .editProxy(let proxy): return "edit-proxy-\(proxy.id.uuidString)"
            case .importCookies(let profile): return "import-cookies-\(profile.id.uuidString)"
            }
        }
    }

    enum Confirmation {
        case deleteProfile(Profile)
        case purgeProfile(Profile)
        case deleteProxy(ProxySettings)
        case removeExtension(SafarierExtensionRecord)
    }

    struct Message: Identifiable {
        let id = UUID()
        var title: String
        var detail: String
    }

    let workspace: SafarierWorkspace
    let credentials: any CredentialStore
    private let proxyTester: ProxyConnectionTester.Test
    private var proxyTestTasks: [UUID: Task<Void, Never>] = [:]
    @Published private(set) var proxyTests: [UUID: ProxyTestState] = [:]

    @Published private(set) var profiles: [Profile] = [] { didSet { profileSearchCache.invalidate() } }
    @Published private(set) var proxies: [ProxySettings] = [] { didSet { profileSearchCache.invalidate() } }
    var profileSearchCache = ProfileSearchCache()
    /// Set by ⌘F, cleared by the search field once it has the focus.
    @Published var wantsSearchFocus = false
    @Published private(set) var userScripts: [SafarierUserScriptRecord] = []
    @Published private(set) var extensions: [SafarierExtensionRecord] = []
    @Published private(set) var running: Set<UUID> = []
    @Published private(set) var starting: Set<UUID> = []
    /// 正在清理网站数据的 profile。
    @Published private(set) var purging: Set<UUID> = []
    @Published var selection: Selection?
    @Published var sheet: Sheet?
    @Published var confirmation: Confirmation?
    @Published var message: Message?

    /// 启动时静默检查到的新版本；`isUpdateBannerDismissed` 只隐藏本轮横幅。
    @Published var availableUpdate: ReleaseInfo?
    @Published var isUpdateBannerDismissed = false
    @Published var isInstallingUpdate = false
    @Published var updateStatusText: String?
    @Published var showingUpdateNotes: ReleaseInfo?

    private var profileEditors: [UUID: ProfileEditorState] = [:]

    func editor(for profile: Profile) -> ProfileEditorState {
        if let editor = profileEditors[profile.id] { return editor }
        let editor = ProfileEditorState(original: profile)
        profileEditors[profile.id] = editor
        return editor
    }

    private func requireSavedProfile(_ profile: Profile) -> Bool {
        guard let editor = profileEditors[profile.id], editor.hasChanges || editor.isSaving else { return true }
        message = Message(title: L10n.text("环境还有未保存的修改"), detail: L10n.text("请先在详情页保存或还原修改。"))
        return false
    }

    private var didCheckForUpdate = false
    private var monitor: Timer?
    private var activationObserver: NSObjectProtocol?
    private var profilesSyncObserver: NSObjectProtocol?

    init(workspace: SafarierWorkspace, credentials: any CredentialStore = KeychainCredentialStore(),
         proxyTester: @escaping ProxyConnectionTester.Test = { try await ProxyConnectionTester.check(proxy: $0, password: $1) }) {
        self.workspace = workspace
        self.credentials = credentials
        self.proxyTester = proxyTester
        reload()
        selection = profiles.first.map { .profile($0.id) } ?? proxies.first.map { .proxy($0.id) }
    }

    deinit {
        for task in proxyTestTasks.values { task.cancel() }
        monitor?.invalidate()
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
        if let profilesSyncObserver {
            DistributedNotificationCenter.default().removeObserver(profilesSyncObserver)
        }
    }

    // MARK: - 读取

    func reload() {
        do {
            let profiles = try workspace.profiles.all()
            let proxies = try workspace.proxies.all()
            for (id, editor) in profileEditors {
                if let profile = profiles.first(where: { $0.id == id }) {
                    editor.receive(profile)
                } else {
                    profileEditors.removeValue(forKey: id)
                }
            }
            if profiles != self.profiles { self.profiles = profiles }
            if proxies != self.proxies {
                let previous = Dictionary(uniqueKeysWithValues: self.proxies.map { ($0.id, $0) })
                let current = Dictionary(uniqueKeysWithValues: proxies.map { ($0.id, $0) })
                let changed = Set(previous.keys).union(current.keys).filter { previous[$0] != current[$0] }
                for id in changed { cancelProxyTest(id) }
                self.proxies = proxies
            }
            let scripts = (try? workspace.userScriptRecords()) ?? []
            if scripts != self.userScripts { self.userScripts = scripts }
            let exts = (try? workspace.extensionRecords()) ?? []
            if exts != self.extensions { self.extensions = exts }
        } catch {
            report(L10n.text("读取数据失败"), error)
        }
        refreshRunningState()
        switch selection {
        case .profile(let id) where profile(id) == nil: selection = nil
        case .proxy(let id) where proxy(id) == nil: selection = nil
        default: break
        }
    }

    /// Runner 是独立进程，状态只能看锁：定时轮询，回到前台时顺便重读数据。
    func startMonitoring() {
        guard monitor == nil else { return }
        checkForUpdateOnLaunch()
        monitor = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRunningState() }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reload()
            }
        }
        startObservingProfilesSync()
    }

    /// 监听同工作目录的跨进程环境配置变更通知（例如浏览器按 ⌘D 新增/撤销启动页签后即时刷新）。
    func startObservingProfilesSync() {
        stopObservingProfilesSync()
        profilesSyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: ProfilesSyncNotification.notificationName,
            object: ProfilesSyncNotification.workspaceScope(for: workspace.root),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    func stopObservingProfilesSync() {
        if let profilesSyncObserver {
            DistributedNotificationCenter.default().removeObserver(profilesSyncObserver)
            self.profilesSyncObserver = nil
        }
    }

    /// 启动后静默查一次；失败（断网、限流）不打扰用户。
    func checkForUpdateOnLaunch() {
        guard !didCheckForUpdate else { return }
        didCheckForUpdate = true
        let current = AboutAndUpdateController.currentVersion
        Task { @MainActor [weak self] in
            guard let status = try? await UpdateChecker.checkLatest(currentVersion: current),
                  case .updateAvailable(_, let latest) = status else { return }
            self?.availableUpdate = latest
        }
    }

    func installAvailableUpdate() {
        guard let release = availableUpdate, !isInstallingUpdate else { return }
        isInstallingUpdate = true
        updateStatusText = L10n.text("准备更新…")
        Task { @MainActor [weak self] in
            do {
                try await AboutAndUpdateController.installUpdateAndRelaunch(release) { text in
                    Task { @MainActor in self?.updateStatusText = text }
                }
                self?.updateStatusText = nil
            } catch {
                self?.updateStatusText = nil
                self?.message = .init(title: L10n.text("更新失败"), detail: DisplayText.describe(error))
            }
            self?.isInstallingUpdate = false
        }
    }

    func refreshRunningState() {
        let now = Set(profiles.map(\.id).filter {
            workspace.isRunning($0) && workspace.runnerPID($0) != getpid()
        })
        if now != running { running = now }
        if !starting.isDisjoint(with: now) { starting.subtract(now) }
    }

    func profile(_ id: UUID) -> Profile? { profiles.first { $0.id == id } }

    func proxy(_ id: UUID) -> ProxySettings? { proxies.first { $0.id == id } }

    func profiles(using proxy: ProxySettings) -> [Profile] {
        profiles.filter { $0.proxyID == proxy.id }
    }

    func testProxy(_ proxy: ProxySettings) {
        guard proxyTestTasks[proxy.id] == nil else { return }
        do {
            let records = try workspace.proxies.all()
            guard let current = records.first(where: { $0.id == proxy.id }) else { throw RepositoryError.notFound(proxy.id) }
            guard !current.needsReconfiguration else { throw ProxyConnectionError.connection }
            let password = current.username?.isEmpty == false ? try credentials.password(forKey: current.credentialKey) : nil
            if current.username?.isEmpty == false, password == nil { throw ProxyConnectionError.missingPassword }
            let tester = proxyTester
            proxyTests[current.id] = .running
            proxyTestTasks[current.id] = Task { @MainActor [weak self] in
                let outcome: ProxyTestState?
                do {
                    outcome = .success(try await tester(current, password))
                } catch is CancellationError {
                    outcome = nil
                } catch {
                    outcome = .failure(DisplayText.describe(error))
                }
                guard !Task.isCancelled, let self else { return }
                // 仅当前未取消的任务负责收尾；旧任务不能清掉后来启动的测试。
                defer { self.proxyTestTasks[current.id] = nil }
                let latest = try? self.workspace.proxies.all()
                guard latest?.first(where: { $0.id == current.id }) == current else {
                    self.proxyTests[current.id] = nil
                    return
                }
                self.proxyTests[current.id] = outcome
            }
        } catch {
            proxyTests[proxy.id] = .failure(DisplayText.describe(error))
        }
    }

    func cancelProxyTest(_ id: UUID) {
        proxyTestTasks.removeValue(forKey: id)?.cancel()
        proxyTests[id] = nil
    }

    /// 空密码表示保留已有密码；关闭认证才删除 Keychain 项。
    func saveProxyValidated(_ draft: ProxySettings, password: String?, isNew: Bool) async throws {
        try saveProxy(draft, password: password, isNew: isNew)
    }

    func saveProxy(_ draft: ProxySettings, password: String?, isNew: Bool) throws {
        var proxy = draft
        proxy.name = proxy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        proxy.host = proxy.host.trimmingCharacters(in: .whitespacesAndNewlines)
        proxy.username = proxy.username?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !proxy.name.isEmpty else { throw ProxyManagementError.emptyName }
        guard !proxy.host.isEmpty else { throw ProxyManagementError.emptyHost }
        if proxy.username?.isEmpty == true { throw ProxyManagementError.emptyUsername }
        try proxy.validate()
        // 仅在编辑已有且开启了认证的代理时读取旧密码，避免无认证代理触碰钥匙串。
        let existing = isNew ? nil : try workspace.proxies.record(id: proxy.id)
        let previous: String? = existing?.username?.isEmpty == false
            ? try credentials.password(forKey: proxy.credentialKey)
            : nil
        let next = proxy.username == nil ? nil : password ?? previous
        if proxy.username != nil, next?.isEmpty != false { throw ProxyManagementError.missingPassword }
        try withProxyPassword(next, previous: previous, key: proxy.credentialKey) {
            if isNew { try workspace.proxies.insert(proxy) }
            else { try workspace.proxies.update(proxy) }
        }
        cancelProxyTest(proxy.id)
        reload()
        selection = .proxy(proxy.id)
    }

    func deleteProxy(_ proxy: ProxySettings) throws {
        // 使用最新磁盘记录，避免侧边栏尚未刷新时删除仍被环境引用的代理。
        let users = try workspace.profiles.all().filter { $0.proxyID == proxy.id }
        guard users.isEmpty else { throw ProxyManagementError.inUse(users.map(\.name)) }
        let previous = try credentials.password(forKey: proxy.credentialKey)
        try withProxyPassword(nil, previous: previous, key: proxy.credentialKey) {
            _ = try workspace.proxies.delete(id: proxy.id)
        }
        cancelProxyTest(proxy.id)
        reload()
    }

    /// 元数据保存失败时恢复原凭据，不能留下“旧配置 + 新密码”。
    private func withProxyPassword(_ password: String?, previous: String?, key: String, write: () throws -> Void) throws {
        func set(_ value: String?) throws {
            if let value { try credentials.setPassword(value, forKey: key) }
            else { try credentials.removePassword(forKey: key) }
        }
        if password != previous { try set(password) }
        do {
            try write()
        } catch {
            let writeError = error
            if password != previous {
                do { try set(previous) }
                catch { throw ProxyManagementError.credentialRollbackFailed }
            }
            throw writeError
        }
    }

    var selectedProfile: Profile? {
        guard case .profile(let id) = selection else { return nil }
        return profile(id)
    }

    func runState(_ id: UUID) -> RunState {
        if running.contains(id) { return .running }
        return starting.contains(id) ? .starting : .stopped
    }

    func proxyBinding(for profile: Profile) -> ProxyBinding {
        switch profile.outbound {
        case .direct: return profile.needsNetworkSelection ? .missing(profile.id) : .direct
        case .container(let name): return .container(name)
        case .proxy(let id):
            return (profile.managedProxy ?? proxy(id)).map(ProxyBinding.proxy) ?? .missing(id)
        }
    }

    // MARK: - Runner

    func launch(_ profile: Profile) {
        guard requireSavedProfile(profile), runState(profile.id) == .stopped else { return }
        guard !profile.isManaged, !profile.needsNetworkSelection else {
            message = Message(title: profile.name, detail: profile.isManaged ? L10n.text("请通过 MCP 启动此环境。") : L10n.text("请重新选择出站方式。"))
            return
        }
        starting.insert(profile.id)
        let logURL = workspace.runnerLogURL(for: profile.id)
        let logOffset = (try? FileManager.default.attributesOfItem(atPath: logURL.path)[.size] as? UInt64) ?? 0
        let spawner = FoundationProcessSpawner { [weak self] exit in
            Task { @MainActor in
                self?.runnerExited(profile, exit, logURL: logURL, logOffset: logOffset)
            }
        }
        do {
            try workspace.launch(profile, launcher: RunnerLauncher(spawner: spawner, logDirectory: workspace.logsDirectory))
            starting.insert(profile.id)
            // 进程活着却一直没拿到锁（卡住）时，别让按钮永远停在"正在启动"。
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                self?.starting.remove(profile.id)
            }
        } catch {
            starting.remove(profile.id)
            report(L10n.text("无法启动「%@」", profile.name), error)
        }
    }

    private func runnerExited(_ profile: Profile, _ exit: ProcessExit, logURL: URL, logOffset: UInt64) {
        starting.remove(profile.id)
        refreshRunningState()
        guard exit.isFailure else { return }
        let reason = exit.uncaughtSignal
            ? L10n.text("Runner 被信号 %lld 结束。", Int(exit.status))
            : L10n.text("Runner 退出码 %lld。", Int(exit.status))
        let detail = [reason, Self.logTail(logURL, from: logOffset), L10n.text("日志：%@", logURL.path)].compactMap { $0 }
        message = Message(title: L10n.text("「%@」启动失败或异常退出", profile.name), detail: detail.joined(separator: "\n\n"))
    }

    /// 只读本次启动后的末尾 64 KiB，避免异常退出时把整份日志搬进主线程。
    static func logTail(_ url: URL, from offset: UInt64, maxLines: Int = 12) -> String? {
        guard maxLines > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let limit: UInt64 = 64 * 1024
        guard let end = try? handle.seekToEnd(), end > offset else { return nil }
        let start = max(offset, end > limit ? end - limit : 0)
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: Int(end - start)) else { return nil }
        // 截断点可能落在 UTF-8 字符中间；保留后面的有效文本，而不是丢掉全部诊断。
        var bytes = data[...]
        if start > offset, let newline = bytes.firstIndex(of: 0x0A) {
            bytes = bytes[bytes.index(after: newline)...]
        }
        let text = String(decoding: bytes, as: UTF8.self)
        let lines = text.split(separator: "\n").suffix(maxLines)
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    func bringToFront(_ profile: Profile) {
        guard let pid = workspace.runnerPID(profile.id),
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.activate(options: [.activateAllWindows])
    }

    /// 和在 Runner 里按 ⌘Q 一样，正常退出、释放锁。
    func stop(_ profile: Profile) {
        guard let pid = workspace.runnerPID(profile.id), pid != getpid() else { return }
        if let app = NSRunningApplication(processIdentifier: pid), app.terminate() { return }
        kill(pid, SIGTERM)
    }

    // MARK: - profile

    /// 校验期间不修改磁盘记录；失败时旧配置仍然完整保留。
    func saveValidated(_ profile: Profile, isNew: Bool,
                       expectedProfile: Profile? = nil, selectSavedProfile: Bool = true) async throws {
        try save(profile, isNew: isNew, selectSavedProfile: selectSavedProfile, expected: expectedProfile)
    }

    func save(_ profile: Profile, isNew: Bool, selectSavedProfile: Bool = true, expected: Profile? = nil) throws {
        if isNew {
            guard !profile.isManaged else { throw ProfileValidationError.conflictingOutbound }
            try workspace.profiles.insert(profile)
        } else {
            try workspace.profiles.update(profile) { records in
                guard let saved = records.first(where: { $0.id == profile.id }) else { throw RepositoryError.notFound(profile.id) }
                if let expected, expected != saved { throw ProfileEditorError.changedExternally }
                guard saved.managedPort == profile.managedPort, !saved.isManaged || saved.outbound == profile.outbound else {
                    throw ProfileValidationError.conflictingOutbound
                }
            }
        }
        reload()
        if selectSavedProfile { selection = .profile(profile.id) }
    }

    /// 复制环境：设置全部照抄、换新 ID，名字加「副本」后缀；网站数据（Cookie、登录状态）不复制。
    @discardableResult
    func duplicate(_ profile: Profile) -> Profile? {
        guard !profile.isManaged, !profile.needsNetworkSelection, requireSavedProfile(profile) else { return nil }
        let name = Profile.duplicateName(for: profile.name, existing: Set(profiles.map(\.name)))
        let copy = profile.duplicated(name: name)
        do {
            // 先给新 ID 写好扩展关联再发布环境：任一步失败都不会出现设置没复制全的环境（指向不存在环境的关联不起作用）。
            try workspace.copyExtensionEnablement(from: profile.id, to: copy.id)
            do {
                try workspace.profiles.insert(copy)
            } catch {
                try? workspace.forgetExtensions(for: copy.id)
                throw error
            }
        } catch {
            report(L10n.text("复制「%@」失败", profile.name), error)
            return nil
        }
        reload()
        selection = .profile(copy.id)
        return copy
    }

    /// 先清数据再删记录：清除失败时记录还在，可以重试。
    func delete(_ profile: Profile, purgeData: Bool) {
        guard runState(profile.id) == .stopped, !purging.contains(profile.id) else { return }
        Task {
            do {
                if purgeData, profile.mode == .persistent {
                    purging.insert(profile.id)
                    defer { purging.remove(profile.id) }
                    try await DataStoreManager().removePersistentData(for: profile.id)
                }
                try workspace.profiles.delete(id: profile.id)
                workspace.removeRunnerArtifacts(for: profile.id)
                // 环境已经删掉：清理扩展里的启用记录失败也不影响结果，遗留的 ID 不会再匹配任何环境。
                try? workspace.forgetExtensions(for: profile.id)
                reload()
            } catch {
                report(L10n.text("删除「%@」失败", profile.name), error)
            }
        }
    }

    func purgeData(_ profile: Profile) {
        guard profile.mode == .persistent, runState(profile.id) == .stopped, !purging.contains(profile.id) else { return }
        purging.insert(profile.id)
        Task {
            defer { purging.remove(profile.id) }
            do {
                try await DataStoreManager().removePersistentData(for: profile.id)
                try? FileManager.default.removeItem(at: workspace.historyURL(for: profile.id))
                message = Message(title: L10n.text("已清理「%@」", profile.name), detail: L10n.text("Cookie、登录状态、本地存储、缓存和浏览历史都已删除，环境配置保留。"))
            } catch {
                report(L10n.text("清理「%@」的数据失败", profile.name), error)
            }
        }
    }

    func importCookies(from raw: String, for profile: Profile) async throws -> CookieImportResult {
        guard profile.mode == .persistent, runState(profile.id) == .stopped, !purging.contains(profile.id) else {
            throw CookieImportError.noValidCookies
        }
        let result = try CookieImportParser.parse(raw)
        await DataStoreManager().importCookies(result.cookies, for: profile.id)
        return result
    }

    private func report(_ title: String, _ error: Error) {
        message = Message(title: title, detail: DisplayText.describe(error))
    }
}


// MARK: - 扩展与油猴脚本管理

extension ManagerModel {
    func importUserScript(for profile: Profile) {
        let panel = NSOpenPanel()
        panel.title = L10n.text("加载油猴脚本")
        panel.message = L10n.text("选择包含 ==UserScript== 元数据的 .user.js 脚本文件")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let result = try workspace.importUserScriptWithReport(from: url)
            try workspace.enableUserScript(result.record.id, for: profile.id)
            reload()
            broadcastProfilesSync()
        } catch {
            report(L10n.text("油猴脚本加载失败"), error)
        }
    }

    func setUserScriptEnabled(_ script: SafarierUserScriptRecord, enabled: Bool, for profile: Profile) {
        do {
            if enabled {
                try workspace.enableUserScript(script.id, for: profile.id)
            } else {
                try workspace.disableUserScript(script.id, for: profile.id)
            }
            reload()
            broadcastProfilesSync()
        } catch {
            report(L10n.text("更新油猴脚本状态失败"), error)
        }
    }

    func setUserScriptGlobal(_ script: SafarierUserScriptRecord, enabled: Bool) {
        do {
            try workspace.setUserScriptGlobal(script.id, enabled: enabled)
            reload()
            broadcastProfilesSync()
        } catch {
            report(L10n.text("更新油猴脚本状态失败"), error)
        }
    }

    func removeUserScript(_ script: SafarierUserScriptRecord) {
        do {
            _ = try workspace.removeUserScript(script.id.uuidString)
            reload()
            broadcastProfilesSync()
        } catch {
            report(L10n.text("删除油猴脚本失败"), error)
        }
    }

    /// On and confirmed. Extensions enabled before their permissions were ever shown count as off.
    func isExtension(_ record: SafarierExtensionRecord, enabledFor profileID: UUID) -> Bool {
        workspace.isExtensionEnabled(record, for: profileID)
    }

    /// nil when the installed copy cannot be read: nothing can be shown, so nothing can be confirmed either.
    func extensionPermissions(_ record: SafarierExtensionRecord) -> ExtensionPermissionSummary? {
        do {
            return try workspace.extensionPermissions(for: record)
        } catch {
            report(L10n.text("启用「%@」失败", record.name), error)
            return nil
        }
    }

    /// `summary` is the list the user was shown and agreed to. A running environment picks the change up right away.
    func enableExtension(_ record: SafarierExtensionRecord, for profile: Profile, consentedTo summary: ExtensionPermissionSummary) {
        do {
            try workspace.enableExtension(record.id, for: profile.id, consentedTo: summary)
            extensionChanged()
        } catch {
            report(L10n.text("启用「%@」失败", record.name), error)
        }
    }

    func disableExtension(_ record: SafarierExtensionRecord, for profile: Profile) {
        do {
            try workspace.disableExtension(record.id, for: profile.id)
            extensionChanged()
        } catch {
            report(L10n.text("停用「%@」失败", record.name), error)
        }
    }

    func notInstalled(_ found: [InstalledSafariExtension]) -> [InstalledSafariExtension] {
        found.filter { !workspace.isInstalled($0, among: extensions) }
    }

    /// Installs only. The caller asks for the permissions next and then calls `enableExtension`.
    func installExtension(from url: URL) -> SafarierExtensionRecord? {
        do {
            let record = try workspace.importExtension(from: url)
            reload()
            return record
        } catch {
            report(L10n.text("安装扩展失败"), error)
            return nil
        }
    }

    private func extensionChanged() {
        reload()
        broadcastProfilesSync()
    }

    func removeExtension(_ ext: SafarierExtensionRecord) {
        do {
            _ = try workspace.removeExtension(id: ext.id)
            extensionChanged()
        } catch {
            report(L10n.text("删除扩展失败"), error)
        }
    }

    private func broadcastProfilesSync() {
        ProfilesSyncNotification.post(scope: ProfilesSyncNotification.workspaceScope(for: workspace.root))
    }
}
