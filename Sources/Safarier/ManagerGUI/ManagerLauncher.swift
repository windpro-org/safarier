import AppKit
import Foundation
import SafarierCore

/// 跨进程唤醒或拉起图形管理器：
/// 1. 管理器在同工作目录下存活时，发本机唤醒通知并激活该进程，避免双开；
/// 2. 管理器未运行（例如已被 ⌘Q 退出）时，在 `.app` 下以多实例模式启动新管理器，
///    裸二进制开发模式下回落为直接拉起当前可执行文件（无参数即进入图形管理器）。
@MainActor
enum ManagerLauncher {
    enum ActionResult: Equatable {
        case wokeRunningManager(pid: Int32)
        case launchedAppBundle(URL)
        case launchedRawExecutable(URL)
        case failed
        /// An earlier request is still waiting for a manager that is starting.
        case requestPending
    }

    /// What the manager should do once it is there.
    enum Request {
        case showMainWindow
        case showQuickSwitcher
    }

    enum Failure: Equatable {
        case launch(String)
        case exited
        case timeout

        var message: String {
            switch self {
            case .launch(let reason): return reason
            case .exited: return L10n.text("环境管理器在启动完成前已退出。")
            case .timeout: return L10n.text("等待环境管理器启动超时。")
            }
        }
    }

    /// Tells a manager that is only just starting to open the quick switcher; one that runs gets a notification.
    /// The value is the process that asked.
    static let quickSwitcherEnvironmentKey = "SAFARIER_QUICK_SWITCHER"

    struct Environment {
        var managerPID: () -> Int32?
        var isProcessAlive: (Int32) -> Bool
        var postWakeupNotification: (String) -> Void
        var activateProcess: (Int32) -> Bool
        var bundleURL: () -> URL
        var executableURL: () -> URL
        var processEnvironment: () -> [String: String]
        var openAppBundle: (URL, [String: String], @escaping @MainActor (Result<Int32, Error>) -> Void) -> Void
        var spawnExecutable: (URL, [String: String]) throws -> Int32
        var requestQuickSwitcher: @MainActor (_ scope: String, _ manager: Int32, _ requester: Int32) -> Void = {
            ManagerLauncher.requestQuickSwitcher(scope: $0, pid: $1, requester: $2)
        }
        /// False while the manager is starting and would miss a notification.
        var isManagerReady: (Int32) -> Bool = { _ in true }
        var retryLater: (@escaping @MainActor () -> Void) -> Void = { retry in
            DispatchQueue.main.asyncAfter(deadline: .now() + ManagerLauncher.retryInterval) { MainActor.assumeIsolated { retry() } }
        }
        var offerRetry: @MainActor (Failure) -> Bool = { ManagerLauncher.offerRetry($0) }
    }

    static func liveEnvironment(workspace: SafarierWorkspace) -> Environment {
        Environment(
            managerPID: { workspace.managerPID() },
            isProcessAlive: { $0 > 0 && (kill($0, 0) == 0 || errno == EPERM) },
            postWakeupNotification: { scope in
                postWakeupNotification(scope: scope)
            },
            activateProcess: { pid in
                NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows]) ?? false
            },
            bundleURL: { Bundle.main.bundleURL },
            executableURL: { RunnerLauncher.currentExecutableURL() },
            processEnvironment: { ProcessInfo.processInfo.environment },
            openAppBundle: { bundle, env, completion in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                configuration.activates = true
                configuration.environment = env
                NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { app, error in
                    let pid = app?.processIdentifier ?? -1
                    DispatchQueue.main.async {
                        if let error { completion(.failure(error)) }
                        else { completion(.success(pid)) }
                    }
                }
            },
            spawnExecutable: { executable, env in
                let process = Process()
                process.executableURL = executable
                process.arguments = []
                process.environment = env
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                try process.run()
                return process.processIdentifier
            },
            isManagerReady: { ManagerLock.readyPID(in: workspace.locksDirectory) == $0 }
        )
    }

    /// The variables a new instance of the app needs from this process.
    static func forwardedEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { ["SAFARIER_HOME", quickSwitcherEnvironmentKey].contains($0.key) && !$0.value.isEmpty }
    }

    static func requester(in environment: [String: String]) -> Int32? {
        environment[quickSwitcherEnvironmentKey].flatMap { Int32($0) }
    }

    nonisolated private static let retryInterval: TimeInterval = 0.1
    /// Together about as long as a manager may take to replace itself.
    private static let maximumRetries = 300
    private static let handoverRetries = 20
    private static var pending: [String: Opening] = [:]

    private static func offerRetry(_ failure: Failure) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.text("无法打开环境管理器")
        alert.informativeText = failure.message
        alert.addButton(withTitle: L10n.text("重试"))
        alert.addButton(withTitle: L10n.text("取消"))
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// For a manager that was started to show the switcher and found another one running, which may itself be starting.
    /// Blocks until that one has been asked; false when there was no request or nobody to ask.
    static func passOnQuickSwitcherRequest(
        workspace: SafarierWorkspace, environment: Environment? = nil, pause: () -> Void = { Thread.sleep(forTimeInterval: retryInterval) }
    ) -> Bool {
        let env = environment ?? liveEnvironment(workspace: workspace)
        guard let requester = Self.requester(in: env.processEnvironment()) else { return false }
        for _ in 0..<maximumRetries {
            guard let pid = env.managerPID() else { return false }
            if env.isManagerReady(pid) {
                env.requestQuickSwitcher(workspace.managerWakeupScope, pid, requester)
                return true
            }
            pause()
        }
        return false
    }

    static func requestQuickSwitcher(scope: String, pid: Int32, requester: Int32) {
        // The manager shows its panel first and activates itself then. Activating it from here could be faster than the
        // notification, and an active manager without a window opens the main window.
        if let app = NSRunningApplication(processIdentifier: pid) { NSApp?.yieldActivation(to: app) }
        DistributedNotificationCenter.default().postNotificationName(
            ManagerWakeup.quickSwitcherNotificationName, object: scope,
            userInfo: [ManagerWakeup.requesterKey: Int(requester)], deliverImmediately: true
        )
    }

    static func postWakeupNotification(scope: String) {
        DistributedNotificationCenter.default().postNotificationName(
            ManagerWakeup.notificationName,
            object: scope,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    /// 供重复启动的管理器进程直接唤醒已有管理器。
    static func wakeExistingManager(pid: Int32?, workspace: SafarierWorkspace) {
        postWakeupNotification(scope: workspace.managerWakeupScope)
        if let pid, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            _ = app.activate(options: [.activateAllWindows])
        }
    }

    @discardableResult
    static func openOrWakeManager(
        workspace: SafarierWorkspace,
        request: Request = .showMainWindow,
        environment: Environment? = nil
    ) -> ActionResult {
        let scope = workspace.managerWakeupScope
        if let opening = pending[scope] {
            opening.request = request
            return .requestPending
        }
        let opening = Opening(workspace: workspace, request: request, env: environment ?? liveEnvironment(workspace: workspace))
        pending[scope] = opening
        return opening.start()
    }

    /// 同一工作区只有一个等待中的请求。系统接受启动请求时，管理器可能还没有拿到锁或开始接收通知。
    @MainActor
    private final class Opening {
        let workspace: SafarierWorkspace
        let scope: String
        let env: Environment
        var request: Request
        private var launchedFor: Request?
        private var result: Result<Int32, Error>?
        private var remaining = maximumRetries
        private var missing = 0

        init(workspace: SafarierWorkspace, request: Request, env: Environment) {
            self.workspace = workspace
            self.scope = workspace.managerWakeupScope
            self.request = request
            self.env = env
        }

        private var owner: Int32? {
            guard let pid = env.managerPID(), env.isProcessAlive(pid) else { return nil }
            return pid
        }

        func start() -> ActionResult {
            if let pid = owner {
                if env.isManagerReady(pid) {
                    ready(pid)
                    return .wokeRunningManager(pid: pid)
                }
                result = .success(pid)
                waitForManager()
                return .requestPending
            }

            launchedFor = request
            var variables = forwardedEnvironment(env.processEnvironment())
            variables[quickSwitcherEnvironmentKey] = request == .showQuickSwitcher ? String(getpid()) : nil
            let bundle = env.bundleURL()
            if bundle.pathExtension == "app" {
                env.openAppBundle(bundle, variables) { [weak self] result in self?.result = result }
                waitForManager()
                return .launchedAppBundle(bundle)
            }

            let executable = env.executableURL()
            do {
                result = .success(try env.spawnExecutable(executable, variables))
                waitForManager()
                return .launchedRawExecutable(executable)
            } catch {
                fail(.launch(DisplayText.describe(error)))
                return .failed
            }
        }

        private func waitForManager() {
            if let pid = owner {
                if env.isManagerReady(pid) { return ready(pid) }
                result = .success(pid)
                missing = 0
            } else if case .failure(let error) = result {
                return fail(.launch(DisplayText.describe(error)))
            } else if case .success(let pid) = result, !env.isProcessAlive(pid) {
                // 切换界面语言时进程可能更换，给接棒的管理器留出拿锁的时间。
                missing += 1
                if missing >= handoverRetries { return fail(.exited) }
            }
            guard remaining > 0 else {
                // 兼容没有就绪标记的旧管理器，快捷切换仍可退回主窗口。
                if launchedFor == nil, request == .showQuickSwitcher, let pid = owner {
                    request = .showMainWindow
                    return ready(pid)
                }
                return fail(.timeout)
            }
            remaining -= 1
            env.retryLater { [weak self] in self?.waitForManager() }
        }

        private func ready(_ pid: Int32) {
            pending[scope] = nil
            // 新管理器自己处理启动请求。再次发送快捷切换会把刚打开的面板关掉。
            guard launchedFor != request else { return }
            if request == .showQuickSwitcher {
                env.requestQuickSwitcher(scope, pid, getpid())
            } else {
                env.postWakeupNotification(scope)
                _ = env.activateProcess(pid)
            }
        }

        private func fail(_ failure: Failure) {
            FileHandle.standardError.write(Data("[manager] \(failure.message)\n".utf8))
            let retry = env.offerRetry(failure)
            pending[scope] = nil
            if retry {
                env.retryLater { [workspace, request, env] in
                    ManagerLauncher.openOrWakeManager(workspace: workspace, request: request, environment: env)
                }
            }
        }
    }
}
