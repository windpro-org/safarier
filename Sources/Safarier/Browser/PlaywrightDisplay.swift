import AppKit

/// Only requested by managed test runs. Screen zero is the menu-bar display.
/// NSScreen.main can change when a window gets focus.
@MainActor
final class PlaywrightTestDisplay: NSObject {
    let screen: NSScreen
    private let secondary: Bool

    init?(_ mode: String?) {
        guard let mode else { return nil }
        let screens = NSScreen.screens
        guard let screen = screens.dropFirst().first ?? (mode == "auto" ? screens.first : nil),
              mode == "secondary" || mode == "auto" else {
            RunnerMain.fail("SAFARIER_TEST_DISPLAY requires a secondary display or auto")
        }
        self.screen = screen
        secondary = screen != screens.first
        super.init()
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited, !app.isActive else {
            RunnerMain.fail("Cannot run managed tests without activating the app")
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: app)
        NotificationCenter.default.addObserver(self, selector: #selector(activated),
            name: NSApplication.didBecomeActiveNotification, object: app)
    }

    @objc private func activated() {
        RunnerMain.fail("Managed test app became active")
    }

    @objc private func screensChanged() {
        guard NSScreen.screens.contains(screen), !secondary || NSScreen.screens.first != screen else {
            RunnerMain.fail("Managed test display disconnected or became primary")
        }
        for window in NSApp.windows where window.isVisible { check(window) }
    }

    func place(_ window: NSWindow) {
        window.ignoresMouseEvents = true
        let area = screen.visibleFrame
        let width = min(window.frame.width, area.width)
        let height = min(window.frame.height, area.height)
        window.setFrame(NSRect(x: floor(area.midX - width / 2), y: floor(area.midY - height / 2),
                               width: width, height: height), display: false)
        check(window)
    }

    func check(_ window: NSWindow) {
        guard window.screen == screen, screen.frame.contains(window.frame), !NSApp.isActive else {
            RunnerMain.fail("Managed test window left its designated display")
        }
        let line = "[playwright-test] secondary=\(secondary) active=\(NSApp.isActive) frame=\(window.frame)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}
