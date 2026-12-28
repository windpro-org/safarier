import AppKit
import WebKit

extension PlaywrightDriver {
    static func modifiers(_ names: [String]) throws -> NSEvent.ModifierFlags {
        var result = NSEvent.ModifierFlags()
        for name in names {
            switch name {
            case "Shift": result.insert(.shift)
            case "Control": result.insert(.control)
            case "Alt": result.insert(.option)
            case "Meta", "ControlOrMeta": result.insert(.command)
            default: throw Failure("Unknown modifier " + name)
            }
        }
        return result
    }

    private static let keys: [String: (UInt16, String)] = [
        "Enter": (36, "\r"), "Tab": (48, "\t"), "Space": (49, " "), "Backspace": (51, "\u{7F}"),
        "Escape": (53, "\u{1B}"), "Home": (115, "\u{F729}"), "End": (119, "\u{F72B}"),
        "PageUp": (116, "\u{F72C}"), "PageDown": (121, "\u{F72D}"), "Delete": (117, "\u{F728}"),
        "ArrowLeft": (123, "\u{F702}"), "ArrowRight": (124, "\u{F703}"),
        "ArrowDown": (125, "\u{F701}"), "ArrowUp": (126, "\u{F700}")
    ]

    static func keySpec(_ key: String) throws -> (UInt16, String, NSEvent.ModifierFlags) {
        var parts = key.components(separatedBy: "+")
        var name = parts.removeLast()
        if name.isEmpty && parts.last == "" { parts.removeLast(); name = "+" }
        var flags = try modifiers(parts)
        if let (code, text) = keys[name] {
            if code >= 115 { flags.insert(.function) }
            return (code, text, flags)
        }
        if name.hasPrefix("Key") && name.count == 4 { name = String(name.suffix(1)).lowercased() }
        if name.hasPrefix("Digit") && name.count == 6 { name = String(name.suffix(1)) }
        let layout = Array("asdfhgzxcv§bqweryt123465=97-80]ou[ip\rlj'k;\\,/nm.\t \u{60}")
        let shift = Array("ASDFHGZXCV±BQWERYT!@#$^%+(&_*)}OU{IP\rLJ\"K:|<?NM>\t ~")
        guard name.count == 1, let character = name.first,
              let index = layout.firstIndex(of: character) ?? shift.firstIndex(of: character) else {
            throw Failure("Unknown key " + key)
        }
        if !layout.contains(character) { flags.insert(.shift) }
        return (UInt16(index), String(flags.contains(.shift) ? shift[index] : layout[index]), flags)
    }

    private func requireOpen(_ view: WKWebView, in window: NSWindow) throws {
        // A closed window may still own its view while an input task is suspended.
        guard view.window === window, session.openControllers.contains(where: { $0.webView === view })
        else { throw Failure("Page closed") }
    }

    private func inputDelay(_ delay: Double, view: WKWebView, window: NSWindow) async throws {
        let end = ContinuousClock.now + .milliseconds(delay)
        while ContinuousClock.now < end {
            try await Task.sleep(until: min(end, .now + .milliseconds(25)), clock: .continuous)
            try requireOpen(view, in: window)
        }
    }

    private func keyPress(_ view: WKWebView, in window: NSWindow, _ key: String, _ delay: Double) async throws {
        let (code, chars, flags) = try Self.keySpec(key)
        window.makeFirstResponder(view)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: chars, charactersIgnoringModifiers: chars.lowercased(),
                isARepeat: false, keyCode: code) else { throw Failure("Key event unavailable") }
            return event
        }
        view.keyDown(with: try event(.keyDown))
        if delay > 0 { try await inputDelay(delay, view: view, window: window) }
        view.keyUp(with: try event(.keyUp))
    }

    private func wheel(_ view: WKWebView, _ point: NSPoint, _ p: Message) throws {
        func delta(_ key: String) throws -> Int32 {
            guard let value = p[key] as? Double, let ticks = Int32(exactly: -value.rounded()) else {
                throw Failure("Invalid wheel delta")
            }
            return ticks
        }
        guard let window = view.window, let screen = NSScreen.screens.first,
              let cg = try CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                   wheel1: delta("deltaY"), wheel2: delta("deltaX"), wheel3: 0)
        else { throw Failure("Wheel unavailable") }
        let position = window.convertPoint(toScreen: point)
        cg.location = NSPoint(x: position.x, y: screen.frame.maxY - position.y)
        // An unposted CGEvent can have no associated NSWindow. Correct its local origin
        // before delivering it directly to this view, never to the global event queue.
        guard let offset = NSEvent(cgEvent: cg)?.locationInWindow else { throw Failure("Invalid wheel location") }
        cg.location = NSPoint(x: cg.location.x + point.x - offset.x, y: cg.location.y - point.y + offset.y)
        guard let event = NSEvent(cgEvent: cg) else { throw Failure("Invalid wheel event") }
        view.scrollWheel(with: event)
    }

    func sendInput(_ view: BrowserWebView, _ method: String, _ p: Message, _ deadline: Date,
                   beforeClick: (@MainActor () async throws -> Void)? = nil) async throws {
        guard let window = view.window else { throw Failure("Page closed") }
        try requireOpen(view, in: window)
        let delay = p["delay"] as? Double ?? 0
        let count = p["clickCount"] as? Int ?? 1
        guard (1...100).contains(count), delay >= 0,
              delay * Double(count) / 1000 < deadline.timeIntervalSinceNow else { throw Failure("Input timeout") }
        switch method {
        case "keyboardPress":
            try await keyPress(view, in: window, p["key"] as? String ?? "", delay)
            return
        case "deleteSelection":
            window.makeFirstResponder(view)
            view.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
            return
        case "keyboardInsertText":
            window.makeFirstResponder(view)
            view.insertText(p["text"] as? String ?? "")
            return
        default: break
        }
        let id = ObjectIdentifier(view)
        let start = cursors[id] ?? .zero
        func windowPoint(_ pos: NSPoint) -> NSPoint {
            view.convert(NSPoint(x: pos.x, y: view.isFlipped ? pos.y : view.bounds.height - pos.y), to: nil)
        }
        if method == "mouseWheel" { return try wheel(view, windowPoint(start), p) }
        guard let x = p["x"] as? Double, let y = p["y"] as? Double else { throw Failure("Missing pointer position") }
        let target = NSPoint(x: x * view.pageZoom, y: y * view.pageZoom)
        guard view.bounds.contains(target) else { throw Failure("Pointer outside viewport") }
        let flags = try Self.modifiers(p["modifiers"] as? [String] ?? [])
        func mouse(_ type: NSEvent.EventType, _ clicks: Int, _ pressure: Float = 0,
                   at pos: NSPoint = target) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(with: type, location: windowPoint(pos), modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: clicks, pressure: pressure)
            else { throw Failure("Mouse event unavailable") }
            return event
        }
        guard let steps = p["steps"] == nil ? 1 : p["steps"] as? Int, (1...1000).contains(steps)
        else { throw Failure("Invalid mouse move steps") }
        // In background windows WebKit routes plain mouseMoved only to scrollbars.
        // Send motion directly to this view, without a preceding mouseDown or a
        // pressed button. WebKit delivers pointermove/mousemove with buttons == 0.
        for step in 1...steps {
            // WebKit reads the system button mask when it builds the DOM event.
            while NSEvent.pressedMouseButtons != 0 {
                guard Date() < deadline else { throw Failure("Mouse move timeout") }
                try await Task.sleep(for: .milliseconds(16))
                try requireOpen(view, in: window)
            }
            guard Date() < deadline else { throw Failure("Mouse move timeout") }
            let ratio = CGFloat(step) / CGFloat(steps)
            let pos = step == steps ? target : NSPoint(x: start.x + (target.x - start.x) * ratio,
                                                     y: start.y + (target.y - start.y) * ratio)
            view.mouseDragged(with: try mouse(.leftMouseDragged, 0, at: pos))
            cursors[id] = pos
            if step < steps {
                try await Task.sleep(for: .milliseconds(2))
                try requireOpen(view, in: window)
            }
        }
        if method == "mouseMove" { return }
        try await beforeClick?()
        try requireOpen(view, in: window)
        guard Date() < deadline else { throw Failure("Click timeout") }
        window.makeFirstResponder(view)
        for n in 1...count {
            let button = p["button"] as? String ?? "left"
            switch button == "left" && flags.contains(.control) ? "right" : button {
            case "right":
                view.managedRightMouseDown(with: try mouse(.rightMouseDown, n, 1),
                                           dismissMenuWithin: session.profile.managedMenuInterval)
                if delay > 0 { try await inputDelay(delay, view: view, window: window) }
                view.rightMouseUp(with: try mouse(.rightMouseUp, n))
            case "middle":
                view.otherMouseDown(with: try mouse(.otherMouseDown, n, 1))
                if delay > 0 { try await inputDelay(delay, view: view, window: window) }
                view.otherMouseUp(with: try mouse(.otherMouseUp, n))
            default:
                view.mouseDown(with: try mouse(.leftMouseDown, n, 1))
                if delay > 0 { try await inputDelay(delay, view: view, window: window) }
                view.mouseUp(with: try mouse(.leftMouseUp, n))
            }
        }
    }
}
