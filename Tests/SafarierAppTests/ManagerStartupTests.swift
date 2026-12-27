import AppKit
import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class ManagerStartupTests: XCTestCase {
    private let workspace = SafarierWorkspace(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    private let bundle = URL(fileURLWithPath: "/Applications/Safarier.app")
    private var launches = 0
    private var holder: Int32?
    private var live: Set<Int32> = []
    private var ready: Int32?
    private var next: (@MainActor () -> Void)?
    private var completion: (@MainActor (Result<Int32, Error>) -> Void)?
    private var failures: [ManagerLauncher.Failure] = []
    private var retry = false
    private var wakeups = 0

    private var environment: ManagerLauncher.Environment {
        var env = ManagerLauncher.liveEnvironment(workspace: workspace)
        env.managerPID = { self.holder }
        env.isProcessAlive = { self.live.contains($0) }
        env.isManagerReady = { self.ready == $0 }
        env.bundleURL = { self.bundle }
        env.openAppBundle = { _, _, completion in
            self.launches += 1
            self.completion = completion
        }
        env.postWakeupNotification = { _ in self.wakeups += 1 }
        env.activateProcess = { _ in true }
        env.retryLater = { step in
            XCTAssertNil(self.next)
            self.next = step
        }
        env.offerRetry = { failure in
            self.failures.append(failure)
            return self.retry
        }
        return env
    }

    @discardableResult
    private func open() -> ManagerLauncher.ActionResult {
        ManagerLauncher.openOrWakeManager(workspace: workspace, environment: environment)
    }

    private func advance(_ ticks: Int = 1) {
        for _ in 0..<ticks {
            guard let step = next else { return }
            next = nil
            step()
        }
    }

    func testCoalescesClicksAndRequiresLiveReadyLockOwner() {
        XCTAssertEqual(open(), .launchedAppBundle(bundle))
        XCTAssertEqual(open(), .requestPending)
        completion?(.success(42))
        ready = 42 // a stale marker alone cannot indicate success
        advance()
        XCTAssertEqual(open(), .requestPending)
        live = [43] // the language relaunch can change the PID
        holder = 43
        advance()
        XCTAssertEqual(open(), .requestPending)
        ready = 43
        advance()
        XCTAssertNil(next)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(launches, 1)
        XCTAssertEqual(open(), .wokeRunningManager(pid: 43))
        XCTAssertEqual(wakeups, 1)
    }

    func testRunningButNotReadyWaitsForNotificationListener() {
        holder = 42
        live = [42]
        XCTAssertEqual(open(), .requestPending)
        advance()
        XCTAssertEqual(wakeups, 0)
        ready = 42
        advance()
        XCTAssertNil(next)
        XCTAssertEqual(wakeups, 1)
        XCTAssertEqual(launches, 0)
    }

    func testEarlyExitOffersRetryOnlyOnceAndIgnoresOldCallback() {
        open()
        let first = completion
        first?(.success(42))
        retry = true
        for _ in 0..<100 where failures.isEmpty { advance() }
        XCTAssertEqual(failures, [.exited])
        retry = false
        advance()
        XCTAssertEqual(launches, 2)
        first?(.failure(CocoaError(.fileReadNoPermission)))
        advance()
        XCTAssertEqual(failures, [.exited])
        completion?(.success(43))
        live = [43]
        holder = 43
        ready = 43
        advance()
        XCTAssertNil(next)
    }

    func testNoSystemReplyAndHangingManagerBothTimeOut() {
        open()
        advance(500)
        XCTAssertEqual(failures, [.timeout])
        holder = 42
        live = [42]
        open()
        advance(500)
        XCTAssertEqual(failures, [.timeout, .timeout])
        XCTAssertNil(next)
        XCTAssertEqual(launches, 1)
    }

    func testDeniedLaunchReportsErrorForBundleAndExecutable() {
        let error = CocoaError(.fileReadNoPermission)
        let expected = ManagerLauncher.Failure.launch(DisplayText.describe(error))
        open()
        completion?(.failure(error))
        advance()
        XCTAssertEqual(failures, [expected])
        XCTAssertNil(next)
        var env = environment
        env.bundleURL = { self.bundle.deletingLastPathComponent() }
        env.spawnExecutable = { _, _ in throw error }
        XCTAssertEqual(ManagerLauncher.openOrWakeManager(workspace: workspace, environment: env), .failed)
        XCTAssertEqual(failures, [expected, expected])
        XCTAssertNil(next)
    }

    func testRunnerClearsBothLaunchModesAndPreservesWorkspace() {
        let keys = ["SAFARIER_RUNNER", "SAFARIER_MANAGED_ID", "SAFARIER_MANAGED_PORT", "SAFARIER_MANAGED_NAME",
                    "SAFARIER_MANAGED_MODEL", "SAFARIER_LANGUAGE_APPLIED", "SAFARIER_GEO_COUNTRY",
                    "SAFARIER_GEO_RELAUNCHED", "SAFARIER_CONTAINER_LEASE", "HOME", "SAFARIER_HOME"]
        var variables = Dictionary(uniqueKeysWithValues: keys.map { ($0, "value") })
        RunnerMain.consumeLaunchEnvironment(keys: variables.keys) { variables.removeValue(forKey: $0) }
        XCTAssertEqual(variables, ["HOME": "value", "SAFARIER_HOME": "value"])
    }
}
