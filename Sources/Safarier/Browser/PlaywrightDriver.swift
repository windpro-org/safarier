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

    var selectors = ""
    var storageScript = ""
    var origins: Set<String> = []
    var fileRoot: URL?
    var downloads: [String: ManagedDownload] = [:]
    var downloadPages: Set<String> = []
    var retainedUploadBytes = 0
    var choices: [ObjectIdentifier: [URL]] = [:]
    var cursors: [ObjectIdentifier: NSPoint] = [:]
    var keepsContextOpen = false
    private var responses: [WKBackForwardListItem: HTTPURLResponse] = [:]
    unowned let session: BrowserSession
    let testDisplay: PlaywrightTestDisplay?
    private let output: FileHandle
    private let writes = DispatchQueue(label: "sh.safarier.playwright.output")
    private var pages: [String: BrowserWindowController] = [:]
    private var elementFrames: [String: String] = [:]
    private var domReady = Set<String>()
    private var reportedURLs: [String: String] = [:]
    private var initialized = false
    private lazy var parser = JSContext()

    private final class Visit {
        var navigation: WKNavigation
        var provisional = false
        var committed = false
        var cancellation: (failure: Failure, until: Date)?
        let commitOnly: Bool
        var result: Result<Void, Failure>?
        init(_ navigation: WKNavigation, commitOnly: Bool) {
            self.navigation = navigation
            self.commitOnly = commitOnly
        }
    }
    private var visits: [ObjectIdentifier: Visit] = [:]

    func complete(_ navigation: WKNavigation?, committed: Bool = false, error: Error? = nil) {
        guard let navigation, let visit = visits.values.first(where: { $0.navigation === navigation }),
              visit.result == nil else { return }
        if committed {
            visit.committed = true
            if !visit.commitOnly { return }
        }
        if let error {
            let failure = Failure("WebKit navigation failed: " + error.localizedDescription)
            let ns = error as NSError
            if visit.committed && ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                // A replacement can start just after the previous document reports cancellation.
                visit.cancellation = (failure, Date(timeIntervalSinceNow: 0.25))
                return
            }
            visit.result = .failure(failure)
        } else {
            visit.result = .success(())
        }
    }

    init(session: BrowserSession, output: FileHandle,
         display: String? = ProcessInfo.processInfo.environment["SAFARIER_TEST_DISPLAY"]) {
        testDisplay = PlaywrightTestDisplay(display)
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

    func event(_ guid: String, _ method: String, _ params: Message = [:]) {
        send(["guid": guid, "method": method, "params": params])
    }

    func create(_ type: String, _ guid: String, _ values: Message = [:], parent: String = "") {
        event(parent, "__create__", ["type": type, "guid": guid, "initializer": values])
    }

    func ref(_ guid: String) -> Message { ["guid": guid] }

    func elementReference(frame: String, selector: String) -> Message {
        let id = "element@" + UUID().uuidString
        elementFrames[id] = frame
        create("ElementHandle", id, ["preview": selector], parent: frame)
        return ref(id)
    }

    private func initialize() {
        create("Tracing", "tracing")
        create("Debugger", "debugger")
        create("APIRequestContext", "request", ["tracing": ref("tracing")])
        create("BrowserContext", "context", ["safarierProtocol": 2, "options": Message(), "tracing": ref("tracing"),
               "debugger": ref("debugger"), "requestContext": ref("request")])
        initialized = true
        for controller in session.openControllers { opened(controller) }
    }

    func pageID(_ controller: BrowserWindowController) -> String? {
        pages.first { $0.value === controller }?.key
    }

    func opened(_ controller: BrowserWindowController) {
        guard initialized, pageID(controller) == nil else { return }
        let id = UUID().uuidString
        keepsContextOpen = false
        pages[id] = controller
        rememberOrigin(controller.webView.url)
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
        cursors[ObjectIdentifier(controller.webView)] = nil
        choices[ObjectIdentifier(controller.webView)] = nil
        domReady.remove(id)
        downloadPages.remove(id)
        trimHistory()
        reportedURLs[id] = nil
        event("page@" + id, "close")
        event("page@" + id, "__dispose__")
        // The SDK recursively disposes the frame's element handles.
        let frame = "frame@" + id
        elementFrames = elementFrames.filter { $0.value != frame }
        event(frame, "__dispose__")
    }

    func started(_ controller: BrowserWindowController, navigation: WKNavigation?) {
        if let navigation, let visit = visits[ObjectIdentifier(controller)], visit.result == nil {
            // Inline redirects may abandon a committed document without didFinish or didFail.
            // Never adopt an error page following a failed provisional load.
            if visit.committed && visit.navigation !== navigation {
                visit.navigation = navigation
                visit.committed = false
                visit.cancellation = nil
            }
            if visit.navigation === navigation { visit.provisional = true }
        }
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
        controller.managedOpener = nil
        guard let id = pageID(controller) else { return }
        choices[ObjectIdentifier(controller.webView)] = nil
        rememberOrigin(controller.webView.url)
        if let item = controller.webView.backForwardList.currentItem, let response = controller.managedResponse {
            responses[item] = response
        }
        trimHistory()
        // A provisional navigation may turn into a download and leave the document intact.
        domReady.remove(id)
        for state in ["commit", "domcontentloaded", "load"] { event("frame@" + id, "loadstate", ["remove": state]) }
        reportURL(controller, force: true)
        event("frame@" + id, "loadstate", ["add": "commit"])
    }

    private func trimHistory() {
        let items = Set(pages.values.flatMap { tab in
            let list = tab.webView.backForwardList
            return list.backList + [list.currentItem].compactMap { $0 } + list.forwardList
        })
        responses = responses.filter { items.contains($0.key) }
    }

    func terminated(_ controller: BrowserWindowController) {
        if let visit = visits[ObjectIdentifier(controller)], visit.result == nil {
            visit.result = .failure(Failure("Web content process terminated"))
        }
        if let id = pageID(controller) { event("page@" + id, "crash") }
    }

    func loaded(_ controller: BrowserWindowController) {
        reportURL(controller)
        guard let id = pageID(controller) else { return }
        if domReady.insert(id).inserted { event("frame@" + id, "loadstate", ["add": "domcontentloaded"]) }
        event("frame@" + id, "loadstate", ["add": "load"])
    }

    private func receive(_ request: Message) async {
        guard let id = request["id"] as? Int, let method = request["method"] as? String,
              let guid = request["guid"] as? String else { return }
        do {
            let result = try await dispatch(guid, method, request["params"] as? Message ?? [:])
            send(["id": id, "result": result])
        } catch {
            let message = (error as? Failure)?.reason ?? error.localizedDescription
            let name: String
            if error is Failure && message == "Page closed" { name = "TargetClosedError" }
            else if error is Failure && message.lowercased().contains("timeout") { name = "TimeoutError" }
            else { name = "Error" }
            send(["id": id, "error": ["error": ["name": name, "message": message, "stack": ""]]])
        }
    }

    private func dispatch(_ guid: String, _ method: String, _ params: Message) async throws -> Message {
        switch method {
        case "initialize" where !initialized:
            selectors = params["selectors"] as? String ?? ""
            storageScript = params["storage"] as? String ?? ""
            guard !selectors.isEmpty, !storageScript.isEmpty, let path = params["fileRoot"] as? String,
                  path.hasPrefix("/") else { throw Failure("Update the MCP controller for managed protocol 2") }
            fileRoot = URL(fileURLWithPath: path)
            initialize()
            return ["context": ref("context")]
        case "storageState" where guid == "context":
            return try await storageState(includeDB: params["indexedDB"] as? Bool == true)
        case "updateSubscription":
            if params["event"] as? String == "download", guid.hasPrefix("page@") {
                let id = String(guid.dropFirst(5))
                if params["enabled"] as? Bool == true { downloadPages.insert(id) }
                else { downloadPages.remove(id) }
            }
            return [:]
        case "waitForEventInfo": return [:]
        case "dispose":
            if !guid.hasPrefix("element@") || elementFrames.removeValue(forKey: guid) != nil {
                event(guid, "__dispose__")
            }
            return [:]
        case "newPage" where guid == "context":
            let controller = session.openTab(in: session.frontmostController, url: nil)
            guard let id = pageID(controller) else { throw Failure("Page unavailable") }
            return ["page": ref("page@" + id)]
        default: break
        }
        if let download = downloads[guid] {
            return try await artifact(download, guid: guid, method: method)
        }
        guard let id = guid.split(separator: "@").last, let tab = pages[String(id)] else {
            if guid.hasPrefix("page@") || guid.hasPrefix("frame@") { throw Failure("Page closed") }
            throw Failure("Unknown channel or unsupported method " + method)
        }
        let view = tab.webView
        let timeout = params["timeout"] as? Double ?? 30_000
        guard timeout.isFinite && timeout >= 0 else { throw Failure("Invalid timeout") }
        let deadline = timeout == 0 ? Date.distantFuture : Date(timeIntervalSinceNow: timeout / 1000)
        switch method {
        case "close":
            if params["runBeforeUnload"] as? Bool == true {
                let accepted = try await view.callAsyncJavaScript(
                    "return window.dispatchEvent(new Event('beforeunload', {cancelable:true}))",
                    arguments: [:], in: nil, contentWorld: .defaultClient)
                guard accepted as? Bool == true else { return [:] }
            }
            keepsContextOpen = pages.count == 1
            tab.window.close()
        case "title":
            return ["value": view.title ?? ""]
        case "goto", "goBack", "goForward":
            return try await navigate(tab, method, params, deadline)
        case "evaluateExpression":
            return try await evaluate(view, params)
        case "mouseMove", "mouseWheel", "mouseClick", "keyboardPress", "keyboardInsertText":
            try await sendInput(view, method, params, deadline)
        case "click", "fill", "press", "waitForSelector", "setInputFiles", "queryCount",
             "innerText", "textContent", "getAttribute", "inputValue", "isVisible", "isHidden",
             "isEnabled", "isDisabled", "isEditable", "isChecked", "focus", "hover":
            return try await interact(tab, method, params, deadline, frame: "frame@" + id)
        case "waitForTimeout":
            let end = Date(timeIntervalSinceNow: (params["waitTimeout"] as? Double ?? 0) / 1000)
            while end.timeIntervalSinceNow > 0 {
                guard pageID(tab) != nil else { throw Failure("Page closed") }
                try await Task.sleep(for: .seconds(min(0.1, end.timeIntervalSinceNow)))
            }
        case "screenshot":
            return try await screenshot(view, params, deadline)
        default: throw Failure("Unsupported Safarier method " + method)
        }
        return [:]
    }

    // A main-frame document can disappear between two readiness checks. Retry only
    // observations, never dispatched input, user expressions or a real JS exception.
    static func contextChanged(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == WKErrorDomain, ns.userInfo["WKJavaScriptExceptionMessage"] == nil else { return false }
        return ns.code == WKError.javaScriptInvalidFrameTarget.rawValue ||
               ns.code == WKError.javaScriptExceptionOccurred.rawValue
    }

    // An explicit WKWebView.load can reload even when only the fragment changed.
    // Confirm the live document and let WebKit perform its native in-page navigation.
    private func changeFragment(in view: WKWebView, to url: URL) async throws -> Bool {
        let target = url.absoluteString
        guard let hash = target.firstIndex(of: "#"), let current = view.url?.absoluteString,
              target != current, current.prefix(while: { $0 != "#" }) == target[..<hash] else { return false }
        let changed = try await view.callAsyncJavaScript("""
            if (location.href.split('#', 1)[0] !== base) return false;
            location.assign(base + fragment);
            return true;
            """, arguments: ["base": String(target[..<hash]), "fragment": String(target[hash...])],
            in: nil, contentWorld: .defaultClient)
        return changed as? Bool == true
    }

    private func navigate(_ tab: BrowserWindowController, _ method: String, _ p: Message, _ deadline: Date) async throws -> Message {
        let view = tab.webView
        let list = view.backForwardList
        var expectedItem: WKBackForwardListItem?
        let navigation: WKNavigation?
        let waitUntil = p["waitUntil"] as? String ?? "load"

        switch method {
        case "goto":
            guard let raw = p["url"] as? String, let url = URL(string: raw),
                  ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil
            else { throw Failure("Navigation refused") }
            if try await changeFragment(in: view, to: url) {
                reportURL(tab)
                try await waitForReadiness(tab, until: waitUntil, deadline: deadline)
                return [:]
            }
            guard tab.load(url, referer: p["referer"] as? String) else { throw Failure("Navigation refused") }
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
        let tabKey = ObjectIdentifier(tab)
        let visit = Visit(navigation, commitOnly: ["commit", "domcontentloaded"].contains(waitUntil))
        visits[tabKey]?.result = .failure(Failure("Navigation superseded"))
        visits[tabKey] = visit
        defer { if visits[tabKey] === visit { visits[tabKey] = nil } }
        while visit.result == nil {
            guard pageID(tab) != nil else { throw Failure("Page closed") }
            if let cancellation = visit.cancellation, Date() >= cancellation.until { throw cancellation.failure }
            // pushState may create multiple entries with the exact same URL.
            if let expectedItem, !visit.provisional, !view.isLoading, list.currentItem === expectedItem {
                reportURL(tab)
                return [:]
            }
            if Date() > deadline { view.stopLoading(); throw Failure("Navigation timeout") }
            try await Task.sleep(for: .milliseconds(20))
        }
        try visit.result?.get()
        let received = tab.managedResponse ?? expectedItem.flatMap { responses[$0] }
        try await waitForReadiness(tab, until: waitUntil, deadline: deadline)
        guard let response = received, let url = response.url?.absoluteString,
              let page = pageID(tab) else { return [:] }
        let key = UUID().uuidString
        let headers = response.allHeaderFields.map { ["name": String(describing: $0.key), "value": String(describing: $0.value)] }
        let timing = Dictionary(uniqueKeysWithValues: ["startTime", "domainLookupStart", "domainLookupEnd", "connectStart",
            "secureConnectionStart", "connectEnd", "requestStart", "responseStart"].map { ($0, -1) })
        create("Request", "request@" + key, ["url": url, "method": "GET", "resourceType": "document",
               "frame": ref("frame@" + page), "headers": [], "isNavigationRequest": true], parent: "page@" + page)
        create("Response", "response@" + key, ["url": url, "request": ref("request@" + key),
               "status": response.statusCode, "statusText": Self.statusText(response.statusCode),
               "timing": timing, "headers": headers, "fromServiceWorker": false], parent: "page@" + page)
        return ["response": ref("response@" + key)]
    }

    // A fragment navigation has no new WKNavigation, but the document may
    // still be loading after an earlier goto returned at commit.
    private func waitForReadiness(_ tab: BrowserWindowController, until waitUntil: String,
                                  deadline: Date) async throws {
        let view = tab.webView
        if waitUntil == "load" {
            while view.isLoading {
                guard pageID(tab) != nil else { throw Failure("Page closed") }
                if Date() > deadline { throw Failure("Navigation timeout") }
                try await Task.sleep(for: .milliseconds(20))
            }
        } else if waitUntil == "domcontentloaded" {
            while view.isLoading {
                guard pageID(tab) != nil else { throw Failure("Page closed") }
                do {
                    let ready = try await view.callAsyncJavaScript("return document.readyState !== 'loading'",
                        arguments: [:], in: nil, contentWorld: .defaultClient)
                    if ready as? Bool == true { break }
                } catch where Self.contextChanged(error) { }
                if Date() > deadline { throw Failure("DOMContentLoaded timeout") }
                try await Task.sleep(for: .milliseconds(20))
            }
            if let id = pageID(tab), domReady.insert(id).inserted {
                event("frame@" + id, "loadstate", ["add": "domcontentloaded"])
            }
        } else if waitUntil == "networkidle" {
            // Public WKWebView has no per-request counter. Wait for a quiet resource timing window.
            var previous: Double?
            var since = Date()
            while Date().timeIntervalSince(since) < 0.5 {
                if Date() > deadline { throw Failure("Network idle timeout") }
                guard pageID(tab) != nil else { throw Failure("Page closed") }
                do {
                    let stamp = try await view.callAsyncJavaScript(
                        "return performance.getEntriesByType('resource').reduce((t,r)=>Math.max(t,r.responseEnd),0)",
                        arguments: [:], in: nil, contentWorld: .defaultClient) as? Double
                    if view.isLoading || stamp != previous { since = Date(); previous = stamp }
                } catch where Self.contextChanged(error) {
                    since = Date()
                    previous = nil
                }
                try await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    static func statusText(_ status: Int) -> String {
        [100: "Continue", 101: "Switching Protocols", 200: "OK", 201: "Created", 202: "Accepted",
         204: "No Content", 205: "Reset Content", 206: "Partial Content", 301: "Moved Permanently",
         302: "Found", 303: "See Other", 304: "Not Modified", 307: "Temporary Redirect",
         308: "Permanent Redirect", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
         404: "Not Found", 405: "Method Not Allowed", 408: "Request Timeout", 409: "Conflict",
         410: "Gone", 413: "Payload Too Large", 418: "I'm a teapot", 422: "Unprocessable Entity",
         429: "Too Many Requests", 500: "Internal Server Error", 501: "Not Implemented",
         502: "Bad Gateway", 503: "Service Unavailable", 504: "Gateway Timeout"][status] ?? ""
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
        return await (async result => {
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
            return encode(await (typeof result === 'function' ? result(decode(argument)) : result));
        })(\(resultCode));
        """
        let value = try await view.callAsyncJavaScript(source, arguments: bindings, in: nil, contentWorld: .page)
        return ["value": value ?? ["v": "undefined"]]
    }
}
