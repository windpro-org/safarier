import XCTest
import AppKit
import WebKit
import SafarierCore
import SafarierWebKit
@testable import Safarier

@MainActor
final class PlaywrightDriverTests: XCTestCase {
    func testStatusTextDoesNotDependOnLocale() {
        XCTAssertEqual(PlaywrightDriver.statusText(200), "OK")
        XCTAssertEqual(PlaywrightDriver.statusText(404), "Not Found")
        XCTAssertEqual(PlaywrightDriver.statusText(599), "")
    }

    func testModifierAndNavigationKeys() throws {
        let (code, text, flags) = try PlaywrightDriver.keySpec("Shift+Tab")
        XCTAssertEqual(code, 48)
        XCTAssertEqual(text, "\t")
        XCTAssertEqual(flags, .shift)
        XCTAssertEqual(try PlaywrightDriver.keySpec("Enter").1, "\r")
        XCTAssertEqual(try PlaywrightDriver.keySpec("PageDown").0, 121)
        XCTAssertEqual(try PlaywrightDriver.keySpec("PageUp").0, 116)
        XCTAssertEqual(try PlaywrightDriver.keySpec("ControlOrMeta+KeyA").2, .command)
        XCTAssertEqual(try PlaywrightDriver.keySpec("Shift+Digit1").1, "!")
        XCTAssertEqual(try PlaywrightDriver.keySpec("Control++").1, "+")
        XCTAssertThrowsError(try PlaywrightDriver.keySpec("Ctrl+KeyX"))
        XCTAssertThrowsError(try PlaywrightDriver.keySpec("Unsupported"))
    }

    func testManagedMenuIntervalIsPerViewAndConsumedOnlyOnce() throws {
        _ = NSApplication.shared
        let view = BrowserWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let other = BrowserWebView(frame: .zero, configuration: WKWebViewConfiguration())
        func event(age: TimeInterval = 0, controlClick: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: controlClick ? .leftMouseDown : .rightMouseDown,
                location: .zero, modifierFlags: controlClick ? [.control] : [],
                timestamp: ProcessInfo.processInfo.systemUptime - age, windowNumber: 0,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        func keepsMenu(_ target: BrowserWebView) throws -> Bool {
            let menu = NSMenu()
            target.willOpenMenu(menu, with: try event())
            return menu.items.contains { $0.identifier == BrowserContextMenu.Added.pageActions }
        }

        view.managedRightMouseDown(with: try event(age: 3), dismissMenuWithin: 10)
        XCTAssertTrue(try keepsMenu(other))
        XCTAssertFalse(try keepsMenu(view))
        XCTAssertTrue(try keepsMenu(view))
        view.managedRightMouseDown(with: try event(age: 3), dismissMenuWithin: 2)
        XCTAssertTrue(try keepsMenu(view))
        view.managedRightMouseDown(with: try event(), dismissMenuWithin: 0)
        XCTAssertTrue(try keepsMenu(view))
        view.managedRightMouseDown(with: try event(), dismissMenuWithin: 10)
        view.rightMouseDown(with: try event())
        XCTAssertTrue(try keepsMenu(view))
        view.managedRightMouseDown(with: try event(), dismissMenuWithin: 10)
        view.mouseDown(with: try event(controlClick: true))
        XCTAssertTrue(try keepsMenu(view))
    }

    func testContextChangesDoNotHideSelectorErrors() {
        let code = WKError.javaScriptExceptionOccurred.rawValue
        XCTAssertTrue(PlaywrightDriver.contextChanged(NSError(domain: WKErrorDomain, code: code)))
        XCTAssertTrue(PlaywrightDriver.contextChanged(NSError(domain: WKErrorDomain, code: WKError.javaScriptInvalidFrameTarget.rawValue)))
        XCTAssertFalse(PlaywrightDriver.contextChanged(NSError(domain: WKErrorDomain, code: code,
            userInfo: ["WKJavaScriptExceptionMessage": "Strict selector matched multiple elements"])))
        XCTAssertFalse(PlaywrightDriver.contextChanged(NSError(domain: NSURLErrorDomain, code: code)))
        XCTAssertFalse(PlaywrightDriver.contextChanged(NSError(domain: WKErrorDomain, code: WKError.webContentProcessTerminated.rawValue)))
    }

    private func session(at root: URL) throws -> BrowserSession {
        _ = NSApplication.shared
        let profile = Profile(name: "Playwright", mode: .ephemeral, spi: [])
        let factory = WebViewConfigurationFactory(credentials: InMemoryCredentialStore())
        let output = try factory.make(profile: profile, proxy: nil, processLanguages: [])
        return BrowserSession(profile: profile, output: output, outboundDescription: "test",
                              diagnostics: SPIDiagnostics(), workspace: SafarierWorkspace(root: root))
    }

    private func windowDriver(_ session: BrowserSession) -> PlaywrightDriver {
        let display = ProcessInfo.processInfo.environment["SAFARIER_TEST_DISPLAY"]
            ?? (NSScreen.screens.count > 1 ? "secondary" : nil)
        let driver = PlaywrightDriver(session: session, output: FileHandle.nullDevice, display: display)
        session.playwright = driver
        return driver
    }

    func testManagedWindowsStayOnTestDisplayAndSelectNewTabs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try session(at: root)
        let driver = windowDriver(session)
        let first = session.openWindow(url: nil, background: true)
        defer { first.window.close() }
        let tab = session.openTab(in: first, url: nil)
        defer { tab.window.close() }
        XCTAssertTrue(first.window.tabGroup?.selectedWindow === tab.window)
        let popup = session.openWindow(url: nil, contentSize: NSSize(width: 720, height: 420))
        defer { popup.window.close() }
        if let display = driver.testDisplay {
            if ProcessInfo.processInfo.environment["SAFARIER_TEST_DISPLAY"] == "secondary" {
                XCTAssertNotEqual(display.screen, NSScreen.screens.first)
            }
            for window in [first.window, tab.window, popup.window] {
                XCTAssertEqual(window.screen, display.screen)
                XCTAssertTrue(display.screen.frame.contains(window.frame))
                XCTAssertTrue(window.ignoresMouseEvents)
                XCTAssertFalse(window.isKeyWindow)
            }
            XCTAssertFalse(NSApp.isActive)
        }
    }

    func testInvalidMouseMoveLeavesCursorInPlace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try session(at: root)
        let driver = windowDriver(session)
        let page = session.openWindow(url: nil, background: true)
        defer { page.window.close() }
        let view = page.webView
        let start = NSPoint(x: 20, y: 30)
        driver.cursors[ObjectIdentifier(view)] = start
        let invalid: [PlaywrightDriver.Message] = [
            ["x": 5.0], ["x": -1.0, "y": 10.0],
            ["x": Double(view.bounds.width / view.pageZoom + 1), "y": 30.0],
            ["x": 2.0, "y": Double(view.bounds.height / view.pageZoom + 1)],
            ["x": 5.0, "y": 6.0, "steps": 0], ["x": 5.0, "y": 6.0, "steps": 1001],
            ["x": 5.0, "y": 6.0, "steps": 1.5]
        ]
        for move in invalid {
            do {
                try await driver.sendInput(view, "mouseMove", move, Date(timeIntervalSinceNow: 1))
                XCTFail("Invalid movement accepted")
            } catch let error as PlaywrightDriver.Failure {
                XCTAssertTrue(["Missing pointer position", "Pointer outside viewport", "Invalid mouse move steps"]
                    .contains(error.reason), error.reason)
            }
            XCTAssertEqual(driver.cursors[ObjectIdentifier(view)], start)
        }
    }

    func testClosedPageRejectsInputWithoutRecreatingCursor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try session(at: root)
        let driver = windowDriver(session)
        let page = session.openWindow(url: nil, background: true)
        let view = page.webView
        page.window.close()
        XCTAssertTrue(session.openControllers.isEmpty)
        let input: PlaywrightDriver.Message = ["x": 10.0, "y": 20.0, "key": "a", "text": "test",
                                               "deltaX": 0.0, "deltaY": 10.0]
        for method in ["mouseMove", "mouseClick", "mouseWheel", "keyboardPress", "keyboardInsertText"] {
            do {
                try await driver.sendInput(view, method, input, Date(timeIntervalSinceNow: 1))
                XCTFail("Closed page accepted " + method)
            } catch let error as PlaywrightDriver.Failure {
                XCTAssertEqual(error.reason, "Page closed")
            }
        }
        XCTAssertTrue(driver.cursors.isEmpty)
    }

    func testStorageOriginsExcludePathsAndRetainSchemeAndPort() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try session(at: root)
        let driver = PlaywrightDriver(session: session, output: FileHandle.nullDevice)
        for url in ["about:blank", "file:///tmp/example", "https://example.test:443/a?q=1#s",
                    "http://example.test:80/", "http://example.test:8080", "https://example.test/b"] {
            driver.rememberOrigin(URL(string: url))
        }
        XCTAssertEqual(driver.origins, ["http://example.test", "http://example.test:8080", "https://example.test"])
    }

    func testRejectedUploadsReleaseTheirReservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try session(at: root)
        let driver = PlaywrightDriver(session: session, output: FileHandle.nullDevice)
        let view = WKWebView(frame: .zero, configuration: session.configuration)
        driver.fileRoot = root
        let file = root.appendingPathComponent("sample.txt")
        let link = root.appendingPathComponent("link")
        try Data([1]).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let previous = 512 * 1024 * 1024 - 1
        driver.retainedUploadBytes = previous
        for (second, reason) in [(link, "Invalid upload"), (file, "Managed upload copies exceed")] {
            do {
                try await driver.chooseFiles(view, paths: [file.path, second.path], selector: "input",
                                             strict: true, deadline: Date(timeIntervalSinceNow: 1))
                XCTFail("Invalid upload reached the file picker")
            } catch let error as PlaywrightDriver.Failure {
                XCTAssertTrue(error.reason.hasPrefix(reason), error.reason)
            }
            XCTAssertTrue(driver.choices.isEmpty)
            XCTAssertEqual(driver.retainedUploadBytes, previous)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["link", "sample.txt"])
        }
    }
}
