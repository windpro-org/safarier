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
            if (el.nodeName !== 'INPUT' || el.type !== 'file' || el.webkitdirectory)
                throw new Error('Expected file input');
            const files = p.payloads || p.localPaths;
            if (!files || (files.length > 1 && !el.multiple)) throw new Error('Invalid file list');
            if (p.payloads) {
                const error = lib.setInputFiles(el, p.payloads);
                if (error) throw new Error(error);
            }
            return {};
        }
        case 'focus': case 'press':
            lib.focusNode(el, method === 'press' && el !== el.getRootNode().activeElement);
            if (el !== el.getRootNode().activeElement) throw new Error('Cannot focus target');
            return {};
        case 'fill': {
            const field = lib.retarget(el, 'follow-label');
            if (!p.force && (!lib.utils.isElementVisible(field) || !lib.elementState(field,'enabled').matches ||
                    !lib.elementState(field,'editable').matches)) return null;
            const result = lib.fill(field,p.value);
            if (result === 'done') return {};
            if (result !== 'needsinput' || field !== field.getRootNode().activeElement) return null;
            const text = field instanceof HTMLInputElement ? p.value.replace(/[\\r\\n]/g, '') : p.value;
            if (!text) {
                // A single placeholder break may make an empty editor's innerText a newline.
                const empty = field.isContentEditable
                    ? !field.textContent && !field.querySelector(':not(p,div,span,br)') && field.querySelectorAll('br').length <= 1
                    : !field.value;
                if (empty) return {};
            }
            // Observe the native edit before page listeners format or replace the field.
            // The temporary entry lives only in this isolated world.
            const record = {accepted:false, dispose() {
                field.removeEventListener('input', observe, true);
                delete globalThis[token];
            }};
            function observe(e) {
                if (e.isTrusted) record.accepted = true;
            }
            field.addEventListener('input', observe, true);
            globalThis[token] = record;
            return {insert:text};
        }
    }
    if (!visible || (!p.force && method === 'click' && !lib.elementState(el,'enabled').matches)) return null;
    const b = el.getBoundingClientRect();
    let left = Math.max(b.left,0), right = Math.min(b.right,innerWidth);
    let top = Math.max(b.top,0), bottom = Math.min(b.bottom,innerHeight);
    const point = force => {
        const x = p.position ? b.left + el.clientLeft + p.position.x : (left+right)/2;
        const y = p.position ? b.top + el.clientTop + p.position.y : (top+bottom)/2;
        if (x < left || x >= right || y < top || y >= bottom) return null;
        return force || lib.expectHitTarget({x,y}, el)==='done' ? {x,y} : null;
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
                    let id = "element@" + UUID().uuidString
                    create("ElementHandle", id, ["preview": p["selector"] ?? "element"], parent: frame)
                    return ["element": ref(id)]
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
                    try await sendInput(view, method == "click" ? "mouseClick" : "mouseMove",
                                        p.merging(result) { _, point in point }, deadline)
                    if method == "click" { try await waitAfterInput(tab, p, deadline) }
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

    private func insert(_ text: String, into tab: BrowserWindowController, token: String, deadline: Date) async throws {
        let view = tab.webView
        let args = ["token": token]
        do {
            if text.isEmpty {
                try await sendInput(view, "deleteSelection", [:], deadline)
            } else {
                try await sendInput(view, "keyboardInsertText", ["text": text], deadline)
            }
            // Do not retry an insertion. A canceled beforeinput never produces an input event.
            while true {
                guard pageID(tab) != nil else { throw Failure("Page closed") }
                let accepted = try await view.callAsyncJavaScript("""
                    const record = globalThis[token];
                    if (!record) throw new Error('Editor document changed');
                    if (record.accepted) record.dispose();
                    return record.accepted;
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
