import WebKit

extension PlaywrightDriver {
    // Construct the SDK's query engine only for the duration of this action.
    // The worker supplies it once, without the two long-lived listener hooks.
    func queryPage(_ view: WKWebView, _ p: Message, _ action: String, extra: Message = [:]) async throws -> Any? {
        guard !selectors.isEmpty else { throw Failure("Update the MCP controller for Playwright selectors") }
        let script = """
        const lib = (() => {
            const module = {};
            \(selectors)
            return new (module.exports.InjectedScript())(globalThis, {
                isUnderTest:false, sdkLanguage:'python', testIdAttributeName:'data-testid',
                stableRafCount:2, browserName:'webkit', shouldPrependErrorPrefix:false,
                isUtilityWorld:true, customEngines:[]
            });
        })();
        const query = selector => {
            if (selector.includes("internal:control=enter-frame")) throw new Error("Frame traversal unavailable");
            return lib.querySelectorAll(lib.parseSelector(selector), document);
        };
        const found = p.selector === undefined ? [] : query(p.selector);
        if (p.strict && found.length > 1) throw new Error("Strict selector matched multiple elements");
        const el = found[0];
        \(action)
        """
        var args = extra
        args["p"] = p
        return try await view.callAsyncJavaScript(script, arguments: args, in: nil, contentWorld: .defaultClient)
    }

    private static let locate = """
    const visible = el && lib.utils.isElementVisible(el);
    if (method === 'queryCount') return {value:found.length};
    if (method === 'isVisible') return {value:!!visible};
    if (method === 'isHidden') return {value:!visible};
    if (method === 'waitForSelector') {
        const ready = {attached: !!el, detached: !el, hidden: !visible, visible: !!visible};
        return ready[p.state || 'visible'] ? {handle:!!visible || p.state === 'attached'} : null;
    }
    if (!el) return null;
    switch (method) {
        case 'innerText': return {value:el.innerText};
        case 'textContent': return {value:el.textContent};
        case 'getAttribute': return el.hasAttribute(p.name) ? {value:el.getAttribute(p.name)} : {};
        case 'inputValue': return {value:lib.retarget(el,'follow-label').value};
        case 'isEnabled': case 'isDisabled': case 'isEditable': case 'isChecked':
            return {value:lib.elementState(el,method.slice(2).toLowerCase()).matches};
        case 'setInputFiles': {
            const field = lib.retarget(el, 'follow-label');
            if (!(field instanceof HTMLInputElement) || field.type !== 'file' || field.webkitdirectory)
                throw new Error('Expected file input');
            const files = p.payloads || p.localPaths;
            if (!files || (files.length > 1 && !field.multiple)) throw new Error('Invalid file list');
            if (p.payloads) {
                const error = lib.setInputFiles(field, p.payloads);
                if (error) throw new Error(error);
            }
            return {};
        }
        case 'focus': case 'press': {
            // A non-focusable selector can leave focus on the current control.
            const reset = method === 'press' && el !== el.getRootNode().activeElement;
            return lib.focusNode(el, reset) === 'error:notconnected' ? null : {};
        }
        case 'fill': {
            const field = lib.retarget(el, 'follow-label');
            if (!p.force && (!lib.utils.isElementVisible(field) || !lib.elementState(field,'enabled').matches ||
                    !lib.elementState(field,'editable').matches)) return null;
            // Select just the matched range. WebKit focuses and notifies its editing host.
            let host = field;
            if (!field.matches('input, textarea')) {
                while (host.isContentEditable && host.parentElement?.isContentEditable)
                    host = host.parentElement;
            }
            const result = lib.fill(field,p.value);
            if (result === 'done') return {};
            if (result !== 'needsinput' || host !== host.getRootNode().activeElement) return null;
            const text = field instanceof HTMLInputElement ? p.value.replace(/[\\r\\n]/g, '') : p.value;
            // An empty rich editor may keep a single placeholder line break.
            const empty = node => node.isContentEditable
                ? !node.textContent && !node.querySelector(':not(p,div,span,br)') && node.querySelectorAll('br').length <= 1
                : !node.value;
            if (!text && empty(field)) return {};

            // Editors that cancel beforeinput may re-render identical text or replace
            // a paragraph. Only use the whole host when the selection was its sole child.
            const scope = field.parentElement === host && host.childNodes.length === 1 ? host : field;
            let input = false, before, changed = false;
            const changes = field.isContentEditable ? new MutationObserver(() => { changed = true; }) : null;
            const normalize = value => value.replace(/\\u200b/g, '').replace(/\\s+/g, ' ');
            function observe(e) {
                if (!e.isTrusted) return;
                if (e.type === 'input') input = true;
                else if (e.target === host) before = e;
            }
            const record = {
                accepted() {
                    if (input) return true;
                    if (!before?.defaultPrevented || !changed || !host.isConnected) return false;
                    const current = field.isConnected ? field : scope;
                    if (!host.contains(current) || !current.isContentEditable) return false;
                    if (!text) return empty(current);
                    const rendered = current.innerText;
                    const expected = normalize(text);
                    return rendered === text || (expected !== '' && normalize(rendered) === expected);
                },
                dispose() {
                    changes?.disconnect();
                    host.removeEventListener('beforeinput', observe, true);
                    host.removeEventListener('input', observe, true);
                    delete globalThis[token];
                }
            };
            if (changes) {
                changes.observe(scope, {subtree:true, childList:true, characterData:true});
                host.addEventListener('beforeinput', observe, true);
            }
            host.addEventListener('input', observe, true);
            globalThis[token] = record;
            return {insert:text};
        }
    }
    if (!visible || (!p.force && method === 'click' && !lib.elementState(el,'enabled').matches)) return null;
    // Measure the requested node, but use the same hit target as the SDK's press guard.
    const target = lib.retarget(el, 'button-link');
    const b = el.getBoundingClientRect();
    let left = Math.max(b.left,0), right = Math.min(b.right,innerWidth);
    let top = Math.max(b.top,0), bottom = Math.min(b.bottom,innerHeight);
    const point = force => {
        const x = p.position ? b.left + el.clientLeft + p.position.x : (left+right)/2;
        const y = p.position ? b.top + el.clientTop + p.position.y : (top+bottom)/2;
        if (x < left || x >= right || y < top || y >= bottom) return null;
        if (force || lib.expectHitTarget({x,y}, target)==='done') return {x,y};
        // An overlay changes the top hit, but not the target's visible geometry.
        // A forced action still goes to the actual frontmost element at this point.
        if (p.force && target.getRootNode().elementsFromPoint(x,y).some(node => target.contains(node)))
            return {x,y};
        return null;
    };
    // Prefer WebKit's actual hit over inferred clips. Only search for a clipped
    // portion if the viewport point misses, even when the action is forced.
    const direct = point(false);
    if (direct) return direct;

    // Out-of-flow boxes escape overflow clips between them and their containing
    // block. Let WebKit resolve the block, including transformed fixed ancestors.
    const clipParent = node => {
        const position = getComputedStyle(node).position;
        if (node instanceof HTMLElement && (position==='fixed' || position==='absolute'))
            return node.offsetParent;
        return node.assignedSlot || node.parentElement || node.getRootNode().host;
    };
    for (let node=clipParent(el); node && node!==document.documentElement; node=clipParent(node)) {
        const style = getComputedStyle(node);
        if (style.display==='contents' || style.display==='inline') continue;
        if (style.overflowX==='visible' && style.overflowY==='visible') continue;
        if (node===document.body) {
            // Propagated body overflow clips the viewport, already intersected above.
            const root = getComputedStyle(document.documentElement);
            if (root.overflowX==='visible' && root.overflowY==='visible' &&
                root.contain==='none' && style.contain==='none') break;
        }
        const rect = node.getBoundingClientRect();
        if (style.overflowX!=='visible') {
            const scale = rect.width / (node.offsetWidth || rect.width || 1);
            left = Math.max(left, rect.left + node.clientLeft * scale);
            right = Math.min(right, rect.left + (node.clientLeft + node.clientWidth) * scale);
        }
        if (style.overflowY!=='visible') {
            const scale = rect.height / (node.offsetHeight || rect.height || 1);
            top = Math.max(top, rect.top + node.clientTop * scale);
            bottom = Math.min(bottom, rect.top + (node.clientTop + node.clientHeight) * scale);
        }
    }
    const clipped = point(p.force);
    if (clipped) return clipped;
    el.scrollIntoView({block:'center',inline:'center',behavior:'instant'});
    return null;
    """

    func interact(_ tab: BrowserWindowController, _ method: String, _ p: Message,
                  _ deadline: Date, frame: String) async throws -> Message {
        let view = tab.webView
        if let position = p["position"] as? Message {
            guard position["x"] is Double, position["y"] is Double else { throw Failure("Invalid click position") }
        }
        if ["press", "fill", "focus"].contains(method) { view.window?.makeFirstResponder(view) }
        let token = method == "fill" ? UUID().uuidString : ""
        var previous: CGPoint?
        while Date() < deadline {
            guard pageID(tab) != nil else { throw Failure("Page closed") }
            let result: Message?
            do {
                result = try await queryPage(view, p, Self.locate, extra: ["method": method, "token": token]) as? Message
            } catch where Self.contextChanged(error) && !(method == "setInputFiles" && p["payloads"] != nil) {
                result = nil
            }
            guard let result else {
                previous = nil
                try await Task.sleep(for: .milliseconds(40))
                continue
            }
            switch method {
            case "waitForSelector":
                if result["handle"] as? Bool == true {
                    guard pageID(tab) != nil else { throw Failure("Page closed") }
                    return ["element": elementReference(frame: frame, selector: p["selector"] as? String ?? "element")]
                }
            case "click", "hover":
                guard let x = result["x"] as? Double, let y = result["y"] as? Double else {
                    throw Failure("Invalid target position")
                }
                let point = CGPoint(x: x, y: y)
                if previous != point && p["force"] as? Bool != true {
                    previous = point
                    try await Task.sleep(for: .milliseconds(25))
                    continue
                }
                if p["trial"] as? Bool != true {
                    let input = p.merging(result) { _, point in point }
                    if method == "click" {
                        guard try await click(tab, input, deadline) else {
                            previous = nil
                            continue
                        }
                        try await waitAfterInput(tab, p, deadline)
                    } else {
                        try await sendInput(view, "mouseMove", input, deadline)
                    }
                }
            case "fill":
                if let value = result["insert"] as? String {
                    try await insert(value, into: tab, token: token, deadline: deadline)
                }
            case "press":
                try await sendInput(view, "keyboardPress", p, deadline)
                try await waitAfterInput(tab, p, deadline)
            case "setInputFiles":
                if let paths = p["localPaths"] as? [String], let selector = p["selector"] as? String {
                    try await chooseFiles(view, paths: paths, selector: selector,
                                          strict: p["strict"] as? Bool == true, deadline: deadline)
                }
            default: return result
            }
            return [:]
        }
        throw Failure(method + " timeout: selector did not become actionable")
    }

    private struct TargetMoved: Error {}

    // Re-evaluate the selector after native motion. Use the SDK hit interceptor
    // only during this press, without installing its global listener hooks.
    private static let guardClick = """
    if (!el || !lib.utils.isElementVisible(el) || !lib.elementState(el, 'enabled').matches) return false;
    if (p.position) {
        const b = el.getBoundingClientRect();
        if (p.x !== b.left + el.clientLeft + p.position.x || p.y !== b.top + el.clientTop + p.position.y)
            return false;
    }
    const guard = lib.setupHitTargetInterceptor(el, 'mouse', {x:p.x, y:p.y}, false);
    if (typeof guard === 'string') return false;
    const controller = new AbortController();
    const stop = () => {
        controller.abort();
        delete globalThis[token];
        return guard.stop() === 'done';
    };
    globalThis[token] = stop;
    const listener = event => {
        if (Math.abs(event.clientX - p.x) <= 1 && Math.abs(event.clientY - p.y) <= 1)
            lib._hitTargetInterceptor(event);
    };
    const options = {capture:true, passive:false, signal:controller.signal};
    for (const type of lib._mouseHitTargetInterceptorEvents) window.addEventListener(type, listener, options);
    window.addEventListener('pagehide', stop, options);
    return true;
    """

    private func click(_ tab: BrowserWindowController, _ p: Message, _ deadline: Date) async throws -> Bool {
        let view = tab.webView
        if p["force"] as? Bool == true {
            try await sendInput(view, "mouseClick", p, deadline)
            return true
        }
        let args = ["token": UUID().uuidString]
        func finish() async throws -> Bool {
            if pageID(tab) == nil { return true }
            do {
                let result = try await view.callAsyncJavaScript("return globalThis[token]?.() ?? true",
                    arguments: args, in: nil, contentWorld: .defaultClient)
                return result as? Bool == true
            } catch where Self.contextChanged(error) { return true }
        }
        do {
            try await sendInput(view, "mouseClick", p, deadline) { [self] in
                try await Task.sleep(for: .milliseconds(25))
                guard pageID(tab) != nil else { throw Failure("Page closed") }
                let ready = try await queryPage(view, p, Self.guardClick, extra: args)
                guard ready as? Bool == true else { throw TargetMoved() }
            }
        } catch is TargetMoved {
            // No button event was sent. Re-locate the target within the original timeout.
            return false
        } catch {
            _ = try? await finish()
            throw error
        }
        // Never retry a dispatched click, even when it navigates or closes its page.
        guard try await finish() else { throw Failure("Click was intercepted") }
        return true
    }

    private func insert(_ text: String, into tab: BrowserWindowController, token: String, deadline: Date) async throws {
        let view = tab.webView
        let args = ["token": token]
        do {
            if text.isEmpty {
                try await sendInput(view, "deleteSelection", [:], deadline)
            } else {
                try await sendInput(view, "keyboardInsertText", ["text": text], deadline)
            }
            // Wait for confirmation without delivering the same insertion twice.
            while true {
                guard pageID(tab) != nil else { throw Failure("Page closed") }
                let accepted = try await view.callAsyncJavaScript("""
                    const record = globalThis[token];
                    if (!record) throw new Error('Editor document changed');
                    const done = record.accepted();
                    if (done) record.dispose();
                    return done;
                    """, arguments: args, in: nil, contentWorld: .defaultClient)
                if accepted as? Bool == true { return }
                if Date() >= deadline { throw Failure("Fill timeout: replacement was not accepted") }
                try await Task.sleep(for: .milliseconds(25))
            }
        } catch {
            _ = try? await view.callAsyncJavaScript("globalThis[token]?.dispose()",
                arguments: args, in: nil, contentWorld: .defaultClient)
            throw error
        }
    }

    private func waitAfterInput(_ tab: BrowserWindowController, _ p: Message, _ deadline: Date) async throws {
        guard p["noWaitAfter"] as? Bool != true else { return }
        try await Task.sleep(for: .milliseconds(30))
        while tab.webView.isLoading && pageID(tab) != nil {
            if Date() >= deadline { throw Failure("Navigation timeout after input") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
