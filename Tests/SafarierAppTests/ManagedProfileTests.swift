import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class ManagedProfileTests: XCTestCase {
    func testControllerRefreshPreservesEditsAndLocksProxy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root)
        let id = UUID()
        let original = try workspace.controllerProfile(id: id, name: "device", port: 1081)
        var editor = ProfileEditorValues(original: original)
        XCTAssertEqual(editor.outboundKind, .proxy)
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
