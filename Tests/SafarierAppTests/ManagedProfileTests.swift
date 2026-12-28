import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class ManagedProfileTests: XCTestCase {
    func testMenuIntervalFollowsEditorSaveResetAndControllerReconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let first = try workspace.controllerProfile(id: UUID(), name: "first", port: 1081)
        let second = try workspace.controllerProfile(id: UUID(), name: "second", port: 1082)
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: first)
        XCTAssertEqual(editor.values.managedMenuInterval, 2)
        editor.values.managedMenuInterval = 10
        XCTAssertTrue(editor.hasChanges)
        XCTAssertEqual(try workspace.profiles.record(id: first.id), first)
        editor.reset(to: first)
        XCTAssertFalse(editor.hasChanges)
        XCTAssertEqual(editor.values.managedMenuInterval, 2)

        for seconds in [3.5, 0, 10, 2] {
            editor.values.managedMenuInterval = seconds
            let saved = await editor.save(using: model, selectSavedProfile: false)
            XCTAssertTrue(saved)
            XCTAssertFalse(editor.hasChanges)
            XCTAssertEqual(try workspace.profiles.record(id: first.id)?.managedMenuInterval, seconds)
            XCTAssertEqual(try workspace.profiles.record(id: second.id), second)
        }
        editor.values.managedMenuInterval = 0.5
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        let reopened = try workspace.controllerProfile(id: first.id, name: "first", port: 1083)
        XCTAssertEqual(reopened.managedMenuInterval, 0.5)
        XCTAssertEqual(reopened.managedProxy?.port, 1083)
        XCTAssertEqual(first.managedMenuInterval, 2, "已启动环境继续使用原有配置")
    }

    func testOldManagedRecordsUseTwoSecondsAndOrdinaryProfilesOmitMenuSettings() throws {
        let id = UUID()
        let ordinary = Profile(id: id, name: "ordinary", mode: .persistent, proxyID: id)
        var form = ProfileEditorValues(original: ordinary)
        form.managedMenuInterval = 0
        let saved = try form.profile(original: ordinary)
        XCTAssertEqual(saved, ordinary)
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        XCTAssertNil(record["managedMenuInterval"])
        record["managedPort"] = 1081
        for value in [nil, -1, 10.5, 0.25, "invalid"] as [Any?] {
            record["managedMenuInterval"] = value
            let profile = try JSONDecoder().decode(Profile.self, from: JSONSerialization.data(withJSONObject: record))
            XCTAssertEqual(profile.managedMenuInterval, 2)
            XCTAssertTrue(profile.isManaged)
        }
    }

    func testControllerRefreshPreservesEditsAndLocksProxy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let id = UUID()
        let original = try workspace.controllerProfile(id: id, name: "device", port: 1081)
        var editor = ProfileEditorValues(original: original)
        XCTAssertEqual(editor.outboundKind, .proxy)
        XCTAssertEqual(editor.timeZoneSource, .proxy)
        XCTAssertEqual(editor.languageSource, .system, "自动语言跟随生效时区")
        XCTAssertTrue(original.spi.contains([.fontAllowlist, .engineTimeZone, .safariAPIs]))
        XCTAssertEqual(original.resolvedLanguages(proxyTimeZone: "America/Los_Angeles"), ["en-US", "en"])
        XCTAssertEqual(original.resolvedLanguages(proxyTimeZone: "Asia/Tokyo"), ["ja-JP", "ja"])
        XCTAssertNil(original.timeZoneIdentifier)
        editor.name = "My Mac"
        editor.outboundKind = .direct
        let edited = try editor.profile(original: original)
        XCTAssertEqual(edited.managedProxy, original.managedProxy)
        XCTAssertEqual(edited.outbound, .proxy(id))
        try workspace.profiles.update(edited)
        let refreshed = try workspace.controllerProfile(id: id, name: "reset", port: 1082)
        XCTAssertEqual(refreshed.name, "My Mac")
        XCTAssertEqual(refreshed.managedProxy?.host, "127.0.0.1")
        XCTAssertEqual(refreshed.managedProxy?.port, 1082)
        XCTAssertEqual(try workspace.profiles.all(), [refreshed])
        XCTAssertTrue(try workspace.proxies.all().isEmpty)
        XCTAssertThrowsError(try workspace.controllerProfile(id: id, name: "device", port: 0))
    }

    func testLegacyManagedRegionMigratesOnceAndRespectsAnExplicitReturnToSystem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let id = UUID()
        let old = try workspace.controllerProfile(id: id, name: "device", port: 1081, initialDeviceModel: MacDeviceModel.macBookAir13M2.id)
        let file = root.appendingPathComponent("profiles.json")
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        record.removeValue(forKey: "managedRegionVersion")
        record["followProxyTimeZone"] = false
        record["languages"] = ["zh-CN"]
        record["spi"] = ["tz"]
        let legacy = try JSONSerialization.data(withJSONObject: ["version": 3, "records": [record]])
        try legacy.write(to: file)

        let migrated = try XCTUnwrap(workspace.profiles.record(id: id))
        XCTAssertTrue(migrated.followProxyTimeZone)
        XCTAssertEqual(migrated.resolvedLanguages(proxyTimeZone: "America/Los_Angeles"), ["zh-CN"])
        XCTAssertEqual(migrated.deviceModel, old.deviceModel)
        XCTAssertEqual(migrated.spi, [.engineTimeZone])
        XCTAssertEqual(try Data(contentsOf: file), legacy, "读取设置时不写文件")
        var editor = ProfileEditorValues(original: migrated)
        editor.timeZoneSource = .system
        try workspace.profiles.update(editor.profile(original: migrated))
        let refreshed = try workspace.controllerProfile(id: id, name: "default", port: 6253)
        XCTAssertFalse(refreshed.followProxyTimeZone)
        XCTAssertNil(refreshed.timeZoneIdentifier)
        XCTAssertEqual(refreshed.languages, ["zh-CN"])
        XCTAssertEqual(refreshed.managedPort, 6253)
    }

    func testMigrationKeepsCustomRegionAndDoesNotChangeOrdinaryProfiles() throws {
        let id = UUID()
        let profile = Profile(id: id, name: "independent", mode: .persistent, proxyID: id)
        let data = try JSONEncoder().encode(profile)
        XCTAssertEqual(try JSONDecoder().decode(Profile.self, from: data), profile)
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(record["managedRegionVersion"])
        record["managedPort"] = 6253
        record["timeZoneIdentifier"] = "Europe/Paris"
        record["followProxyLanguages"] = true
        let migrated = try JSONDecoder().decode(Profile.self, from: JSONSerialization.data(withJSONObject: record))
        XCTAssertFalse(migrated.followProxyTimeZone)
        XCTAssertEqual(migrated.timeZoneIdentifier, "Europe/Paris")
        XCTAssertTrue(migrated.followProxyLanguages)
    }

    func testInitialModelAppliesOnlyToNewControllerProfiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let id = UUID()
        let initial = MacDeviceModel.macBookAir13M2.id
        let original = try workspace.controllerProfile(id: id, name: "device", port: 6253, initialDeviceModel: initial)
        XCTAssertEqual(original.deviceModel, initial)
        let edited = MacDeviceModel.macStudioM2Ultra.id
        for choice in [edited, nil] {
            let saved = try XCTUnwrap(workspace.profiles.record(id: id))
            var editor = ProfileEditorValues(original: saved)
            editor.deviceModel = choice
            try workspace.profiles.update(editor.profile(original: saved))
            let refreshed = try workspace.controllerProfile(id: id, name: "device", port: 1081, initialDeviceModel: initial)
            XCTAssertEqual(refreshed.deviceModel, choice)
            XCTAssertEqual(refreshed.managedProxy?.port, 1081)
        }
        XCTAssertThrowsError(try workspace.controllerProfile(id: UUID(), name: "invalid", port: 6253, initialDeviceModel: "bad"))
        XCTAssertEqual(try workspace.profiles.all().count, 1)
    }

    func testContainerSelectionAndLegacyRoutes() throws {
        var form = ProfileEditorValues(original: nil)
        form.name = "container"
        form.outboundKind = .container
        XCTAssertThrowsError(try form.profile(original: nil))
        form.containerNetwork = "private-network"
        let profile = try form.profile(original: nil)
        let data = try JSONDocumentStore<Profile>.encode([profile])
        let saved = try XCTUnwrap(JSONDocumentStore<Profile>.decode(data).first)
        XCTAssertEqual(saved.outbound, .container("private-network"))
        XCTAssertEqual(ProfileEditorValues(original: saved).containerNetwork, "private-network")
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        legacy.removeValue(forKey: "containerNetwork")
        legacy["nodeName"] = "unavailable"
        let old = try JSONDecoder().decode(Profile.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(old.needsNetworkSelection)
        XCTAssertThrowsError(try ProfileEditorValues(original: old).profile(original: old))
    }
}
