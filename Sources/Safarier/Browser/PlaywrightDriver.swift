import AppKit
import WebKit
import JavaScriptCore

/// A persistent context over the worker's inherited Playwright pipe. Ordinary sessions never create one.
@MainActor
final class PlaywrightDriver {
    typealias Message = [String: Any]
    struct Failure: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    private unowned let session: BrowserSession
    private let output: FileHandle
    private let writes = DispatchQueue(label: "sh.safarier.playwright.output")
    private var pages: [String: BrowserWindowController] = [:]
    private var reportedURLs: [String: String] = [:]
    private var initialized = false
    private lazy var parser = JSContext()

    private final class Visit {
        let page: ObjectIdentifier
        var provisional = false
        let commitOnly: Bool
        var result: Result<Void, Failure>?
        init(_ controller: BrowserWindowController, commitOnly: Bool) {
            self.page = ObjectIdentifier(controller)
            self.commitOnly = commitOnly
        }
    }
    private var visits: [WKNavigation: Visit] = [:]

    func complete(_ navigation: WKNavigation?, committed: Bool = false, error: Error? = nil) {
        guard let navigation, let visit = visits[navigation], visit.result == nil,
              !committed || visit.commitOnly else { return }
        if let error {
            visit.result = .failure(Failure("WebKit navigation failed: " + error.localizedDescription))
        } else {
            visit.result = .success(())
        }
    }

    init(session: BrowserSession, output: FileHandle) {
        self.session = session
        self.output = output
    }

    func start() {
        signal(SIGPIPE, SIG_IGN)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let input = FileHandle.standardInput
            func read(_ count: Int) throws -> Data {
                var data = Data()
                while data.count < count {
                    guard let next = try input.read(upToCount: count - data.count), !next.isEmpty else {
                        throw Failure("End of pipe")
                    }
                    data.append(next)
                }
                return data
            }
            do {
                while true {
                    let size = try read(4).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
                    guard size > 0, size <= 16 * 1024 * 1024,
                          let request = try JSONSerialization.jsonObject(with: read(size)) as? Message else { break }
                    Task { @MainActor [weak self] in await self?.receive(request) }
                }
            } catch { }
            // EOF is authoritative, including a worker crash while a page is unresponsive.
            exit(0)
        }
    }

    private func send(_ message: Message) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { exit(1) }
        var size = UInt32(data.count).littleEndian
        let frame = Data(bytes: &size, count: 4) + data
        writes.async { [output] in
            do { try output.write(contentsOf: frame) } catch { exit(1) }
        }
    }

    private func event(_ guid: String, _ method: String, _ params: Message = [:]) {
        send(["guid": guid, "method": method, "params": params])
    }

    private func create(_ type: String, _ guid: String, _ values: Message = [:], parent: String = "") {
        event(parent, "__create__", ["type": type, "guid": guid, "initializer": values])
    }

    private func ref(_ guid: String) -> Message { ["guid": guid] }

    private func initialize() {
        create("Tracing", "tracing")
        create("Debugger", "debugger")
        create("APIRequestContext", "request", ["tracing": ref("tracing")])
        create("BrowserContext", "context", ["options": Message(), "tracing": ref("tracing"),
               "debugger": ref("debugger"), "requestContext": ref("request")])
        initialized = true
        for controller in session.openControllers { opened(controller) }
    }

    private func pageID(_ controller: BrowserWindowController) -> String? {
        pages.first { $0.value === controller }?.key
    }

    func opened(_ controller: BrowserWindowController) {
        guard initialized, pageID(controller) == nil else { return }
        let id = UUID().uuidString
        pages[id] = controller
        // WebKit owns popup loads, including the opener and its initial navigation.
        let pending = controller.managedNavigation != nil || controller.deferredURL != nil ||
            (controller.isPopup && controller.webView.url == nil)
        if !pending, !controller.isPopup, controller.webView.url == nil, !controller.webView.isLoading {
            controller.webView.loadHTMLString("<!doctype html><title></title><body></body>", baseURL: nil)
        }
        let states = pending || controller.webView.isLoading ? [] : ["commit", "domcontentloaded", "load"]
        let url = controller.webView.url?.absoluteString ?? "about:blank"
        reportedURLs[id] = url
        create("Frame", "frame@" + id, ["name": "", "url": url,
                                       "loadStates": states], parent: "context")
        create("Page", "page@" + id, ["mainFrame": ref("frame@" + id)], parent: "context")
        event("context", "page", ["page": ref("page@" + id)])
    }

    func closed(_ controller: BrowserWindowController) {
        guard let id = pageID(controller) else { return }
        pages[id] = nil
        reportedURLs[id] = nil
        event("page@" + id, "close")
        event("page@" + id, "__dispose__")
        event("frame@" + id, "__dispose__")
    }

    func started(_ controller: BrowserWindowController, navigation: WKNavigation?) {
        if let navigation { visits[navigation]?.provisional = true }
        guard let id = pageID(controller) else { return }
        for state in ["commit", "domcontentloaded", "load"] { event("frame@" + id, "loadstate", ["remove": state]) }
    }

    func urlChanged(_ controller: BrowserWindowController) {
        // pushState and fragment changes update the URL without a document commit.
        if !controller.webView.isLoading { reportURL(controller) }
    }

    private func reportURL(_ controller: BrowserWindowController, force: Bool = false) {
        guard let id = pageID(controller), let url = controller.webView.url?.absoluteString,
              force || reportedURLs[id] != url else { return }
        reportedURLs[id] = url
        event("frame@" + id, "navigated", ["url": url, "name": ""])
    }

    func committed(_ controller: BrowserWindowController) {
        guard let id = pageID(controller) else { return }
        reportURL(controller, force: true)
        event("frame@" + id, "loadstate", ["add": "commit"])
    }

    func terminated(_ controller: BrowserWindowController) {
        for visit in visits.values where visit.page == ObjectIdentifier(controller) && visit.result == nil {
            visit.result = .failure(Failure("Web content process terminated"))
        }
        if let id = pageID(controller) { event("page@" + id, "crash") }
    }

    func loaded(_ controller: BrowserWindowController) {
        reportURL(controller)
        guard let id = pageID(controller) else { return }
        for state in ["domcontentloaded", "load"] { event("frame@" + id, "loadstate", ["add": state]) }
    }

    private func receive(_ request: Message) async {
        guard let id = request["id"] as? Int, let method = request["method"] as? String,
              let guid = request["guid"] as? String else { return }
        do {
            let result = try await dispatch(guid, method, request["params"] as? Message ?? [:])
            send(["id": id, "result": result])
        } catch {
            let message = (error as? Failure)?.reason ?? error.localizedDescription
            send(["id": id, "error": ["error": ["name": "Error", "message": message, "stack": ""]]])
        }
    }

    private func dispatch(_ guid: String, _ method: String, _ params: Message) async throws -> Message {
        switch method {
        case "initialize" where !initialized:
            initialize()
            return ["context": ref("context")]
        case "updateSubscription", "waitForEventInfo": return [:]
        case "dispose":
            event(guid, "__dispose__")
            return [:]
        case "newPage" where guid == "context":
            let controller = session.openTab(in: session.frontmostController, url: nil, background: true)
            guard let id = pageID(controller) else { throw Failure("Page unavailable") }
            return ["page": ref("page@" + id)]
        default: break
        }
        guard let id = guid.split(separator: "@").last, let tab = pages[String(id)] else {
            throw Failure("Unknown channel or unsupported method " + method)
        }
        let view = tab.webView
        let timeout = params["timeout"] as? Double ?? 30_000
        let deadline = timeout == 0 ? Date.distantFuture : Date(timeIntervalSinceNow: timeout / 1000)
        switch method {
        case "close":
            tab.window.close()
        case "title":
            return ["value": view.title ?? ""]
        case "goto", "goBack", "goForward":
            return try await navigate(tab, method, params, deadline)
        case "evaluateExpression":
            return try await evaluate(view, params)
        case "click", "fill", "press", "keyboardPress", "waitForSelector", "mouseWheel":
            return try await interact(view, method, params, deadline, frame: "frame@" + id)
        case "waitForTimeout":
            try await Task.sleep(for: .milliseconds(max(0, params["waitTimeout"] as? Double ?? 0)))
        case "screenshot":
            return try await screenshot(view, params)
        default: throw Failure("Unsupported Safarier method " + method)
        }
        return [:]
    }

    private func navigate(_ tab: BrowserWindowController, _ method: String, _ p: Message, _ deadline: Date) async throws -> Message {
        let view = tab.webView
        let previousURL = view.url
        let list = view.backForwardList
        var expectedItem: WKBackForwardListItem?
        var repeatedFragment = false
        let navigation: WKNavigation?
        let waitUntil = p["waitUntil"] as? String ?? "load"
        guard waitUntil != "networkidle" else { throw Failure("Safarier does not expose networkidle") }
        switch method {
        case "goto":
            guard let raw = p["url"] as? String, let url = URL(string: raw),
                  ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil,
                  tab.load(url, referer: p["referer"] as? String) else { throw Failure("Navigation refused") }
            repeatedFragment = url.fragment != nil && url == previousURL
            navigation = tab.managedNavigation
        case "goBack":
            expectedItem = list.backItem
            navigation = view.goBack()
        default:
            expectedItem = list.forwardItem
            navigation = view.goForward()
        }
        guard let navigation else { return [:] }
        // isLoading may still be false before WebKit starts a provisional load.
        // A subsequent internal error page must never complete the original visit.
        let visit = Visit(tab, commitOnly: waitUntil == "commit")
        visits[navigation] = visit
        defer { visits[navigation] = nil }
        while visit.result == nil {
            guard pageID(tab) != nil else { throw Failure("Page closed") }
            // pushState may create multiple entries with the exact same URL.
            let traversed = expectedItem != nil && list.currentItem === expectedItem
            if !visit.provisional, !view.isLoading, view.url != nil,
               view.url != previousURL || traversed || repeatedFragment {
                reportURL(tab)
                return [:]
            }
            if Date() > deadline { view.stopLoading(); throw Failure("Navigation timeout") }
            try await Task.sleep(for: .milliseconds(20))
        }
        try visit.result?.get()
        guard let response = tab.managedResponse, let url = response.url?.absoluteString,
              let page = pageID(tab) else { return [:] }
        let key = UUID().uuidString
        let headers = response.allHeaderFields.map { ["name": String(describing: $0.key), "value": String(describing: $0.value)] }
        let timing = Dictionary(uniqueKeysWithValues: ["startTime", "domainLookupStart", "domainLookupEnd", "connectStart",
            "secureConnectionStart", "connectEnd", "requestStart", "responseStart"].map { ($0, -1) })
        create("Request", "request@" + key, ["url": url, "method": "GET", "resourceType": "document",
               "frame": ref("frame@" + page), "headers": [], "isNavigationRequest": true], parent: "page@" + page)
        create("Response", "response@" + key, ["url": url, "request": ref("request@" + key),
               "status": response.statusCode, "statusText": HTTPURLResponse.localizedString(forStatusCode: response.statusCode),
               "timing": timing, "headers": headers, "fromServiceWorker": false], parent: "page@" + page)
        return ["response": ref("response@" + key)]
    }

    private func screenshot(_ view: WKWebView, _ p: Message) async throws -> Message {
        for key in ["mask", "style", "maskColor", "animations", "caret", "scale", "omitBackground"] where p[key] != nil {
            throw Failure("Unsupported Safarier screenshot option: " + key)
        }
        let config = WKSnapshotConfiguration()
        if let clip = p["clip"] as? [String: Double], let x = clip["x"], let y = clip["y"],
           let w = clip["width"], let h = clip["height"] {
            config.rect = CGRect(x: x, y: y, width: w, height: h)
        } else if p["fullPage"] as? Bool == true {
            let size = try await view.evaluateJavaScript("[document.documentElement.scrollWidth, document.documentElement.scrollHeight]")
            if let values = size as? [Double], values.count == 2 {
                config.rect = CGRect(x: 0, y: 0, width: values[0], height: values[1])
            }
        }
        if !config.rect.isNull && (config.rect.isEmpty || config.rect.width * config.rect.height > 32_000_000) {
            throw Failure("Invalid screenshot dimensions")
        }
        let image = try await view.takeSnapshot(configuration: config)
        let jpeg = p["type"] as? String == "jpeg"
        let quality = (p["quality"] as? Double ?? 80) / 100
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: jpeg ? .jpeg : .png, properties: [.compressionFactor: quality])
        else { throw Failure("Snapshot failed") }
        return ["binary": data.base64EncodedString()]
    }
}

// Explicit Playwright actions. No user scripts or persistent page bindings.
extension PlaywrightDriver {
    private func evaluate(_ view: WKWebView, _ p: Message) async throws -> Message {
        guard let expression = p["expression"] as? String else { throw Failure("Missing expression") }
        let argument = (p["arg"] as? Message)?["value"] ?? ["v": "undefined"]
        // Parse without executing. WebKit evaluates the command once, even if the
        // command itself throws SyntaxError. Never ask the page to compile a string.
        let code = expression.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ";")))
        let wrapped = "(\n\(code)\n)"
        guard let parser, let script = JSStringCreateWithCFString(wrapped as CFString) else {
            throw Failure("JavaScript parser unavailable")
        }
        defer { JSStringRelease(script) }
        var bindings: Message = ["argument": argument]
        let resultCode: String
        if JSCheckScriptSyntax(parser.jsGlobalContextRef, script, nil, 1, nil) {
            resultCode = wrapped
        } else {
            // Script evaluation supplies the completion value of a statement list.
            // Block scope keeps repeated let/const declarations local to this call.
            let result = try await view.evaluateJavaScript("{\n\(expression)\n}")
            guard let result else { return ["value": ["v": "undefined"]] }
            bindings["completionValue"] = result
            resultCode = "completionValue"
        }
        let source = """
        const refs = new Map();
        function decode(x) {
            if ('ref' in x) return refs.get(x.ref);
            if ('v' in x) return ({null:null, undefined:undefined, NaN:NaN, Infinity:Infinity, '-Infinity':-Infinity, '-0':-0})[x.v];
            if ('a' in x || 'o' in x) {
                const result = x.a ? [] : Object.create(null);
                refs.set(x.id, result);
                if (x.a) for (const item of x.a) result.push(decode(item));
                else for (const item of x.o) result[item.k] = decode(item.v);
                return result;
            }
            return x.s ?? x.b ?? x.n;
        }
        const seen = new Map();
        function encode(v) {
            if (v === null || v === undefined) return {v:String(v)};
            if (typeof v === 'string') return {s:v};
            if (typeof v === 'boolean') return {b:v};
            if (typeof v === 'number') return Number.isFinite(v) ? {n:v} : {v:String(v)};
            if (typeof v === 'bigint') return {bi:String(v)};
            if (typeof v !== 'object') return {v:'undefined'};
            if (seen.has(v)) return {ref:seen.get(v)};
            const id = seen.size + 1;
            seen.set(v, id);
            if (Array.isArray(v)) return {id, a:v.map(encode)};
            return {id, o:Object.entries(v).map(([k,item]) => ({k,v:encode(item)}))};
        }
        const result = \(resultCode);
        return encode(await (typeof result === 'function' ? result(decode(argument)) : result));
        """
        let value = try await view.callAsyncJavaScript(source, arguments: bindings, in: nil, contentWorld: .page)
        return ["value": value ?? ["v": "undefined"]]
    }

    private func interact(_ view: WKWebView, _ method: String, _ p: Message, _ deadline: Date, frame: String) async throws -> Message {
        let script = """
        if (p.modifiers?.length || p.position || p.delay || p.clickCount > 1 || (p.button && p.button !== 'left'))
            throw new Error('Unsupported Safarier input option');
        if (method === 'mouseWheel') { window.scrollBy(p.deltaX, p.deltaY); return true; }
        const matches = p.selector ? document.querySelectorAll(p.selector.replace(/^css=/, '')) : [document.activeElement];
        if (p.strict && matches.length > 1) throw new Error('Selector matched multiple elements');
        const el = matches[0];
        const visible = el && el.getClientRects().length > 0 && getComputedStyle(el).visibility !== 'hidden';
        if (method === 'waitForSelector') {
            switch (p.state) {
                case 'attached': return !!el;
                case 'detached': return !el;
                case 'hidden': return !visible;
                default: return !!visible;
            }
        }
        if (!el || (!p.force && p.selector && (!visible || el.disabled))) return false;
        if (p.trial) return true;
        el.scrollIntoView({block:'nearest'});
        el.focus();
        if (method === 'click') {
            el.click();
        } else if (method === 'fill') {
            if (el.isContentEditable) el.textContent = p.value;
            else if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) {
                if (el.readOnly) return false;
                el.value = p.value;
            } else throw new Error('Expected editable field');
            el.dispatchEvent(new InputEvent('input', {bubbles:true, data:p.value}));
            el.dispatchEvent(new Event('change', {bubbles:true}));
        } else {
            if (el.dispatchEvent(new KeyboardEvent('keydown', {key:p.key, bubbles:true, cancelable:true}))) {
                if (p.key === 'Enter' && el.form) el.form.requestSubmit();
                else if (p.key === 'Backspace') document.execCommand('delete');
                else if (p.key.length === 1) document.execCommand('insertText', false, p.key);
            }
            el.dispatchEvent(new KeyboardEvent('keyup', {key:p.key, bubbles:true}));
        }
        return true;
        """
        while true {
            let ready = try await view.callAsyncJavaScript(script, arguments: ["method": method, "p": p],
                                                           in: nil, contentWorld: .defaultClient)
            if ready as? Bool == true { break }
            guard Date() < deadline else { throw Failure("Selector timeout") }
            try await Task.sleep(for: .milliseconds(50))
        }
        if method == "waitForSelector", !["detached", "hidden"].contains(p["state"] as? String ?? "") {
            let id = "element@" + UUID().uuidString
            create("ElementHandle", id, ["preview": p["selector"] ?? "element"], parent: frame)
            return ["element": ref(id)]
        }
        return [:]
    }
}
