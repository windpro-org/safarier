import XCTest
import SafarierCore
import SafarierNetwork
@testable import Safarier

@MainActor
final class ManagerFixesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mgr-fix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("SAFARIER_HOME", root.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("SAFARIER_HOME")
        try? FileManager.default.removeItem(at: root)
    }

    private var workspace: SafarierWorkspace { SafarierWorkspace(root: root) }

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    func testGUIProfileDeleteRemovesArtifacts() throws {
        let profile = Profile(name: "gone", mode: .ephemeral)
        try workspace.profiles.insert(profile)
        let log = workspace.runnerLogURL(for: profile.id)
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: log)
        let model = ManagerModel(workspace: workspace)
        model.delete(profile, purgeData: false)
        spin(until: { model.profiles.isEmpty && !FileManager.default.fileExists(atPath: log.path) })
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
    }

    func testProfileSearchFindsAccountLabelsAndNotes() throws {
        let proxy = ProxySettings(name: "US account exit", kind: .socks5, host: "proxy.example", port: 1080)
        try workspace.proxies.insert(proxy)
        let account = Profile(name: "Work browser", mode: .persistent, proxyID: proxy.id, notes: "alice@example.com billing")
        let other = Profile(name: "Personal", mode: .persistent, notes: "bob@example.com")
        try workspace.profiles.insert(account)
        try workspace.profiles.insert(other)
        let model = ManagerModel(workspace: workspace)
        XCTAssertEqual(model.profiles(matching: "alice").map(\.id), [account.id])
        XCTAssertEqual(model.profiles(matching: "US account").map(\.id), [account.id])
        XCTAssertEqual(Set(model.profiles(matching: "").map(\.id)), [account.id, other.id])
    }

    func testCustomRegionMustNotBeEmpty() {
        typealias E = ProfileEditorView
        XCTAssertNotNil(E.customRegionError(languageSource: .custom, languages: " , ", timeZoneSource: .system, timeZone: ""))
        XCTAssertNotNil(E.customRegionError(languageSource: .system, languages: "", timeZoneSource: .custom, timeZone: "  "))
        XCTAssertNil(E.customRegionError(languageSource: .custom, languages: "th-TH, th", timeZoneSource: .custom, timeZone: "Asia/Bangkok"))
        XCTAssertNil(E.customRegionError(languageSource: .proxy, languages: "", timeZoneSource: .system, timeZone: ""))
    }
}
