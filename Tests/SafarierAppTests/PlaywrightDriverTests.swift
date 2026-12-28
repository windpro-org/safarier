import XCTest
import AppKit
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
}
