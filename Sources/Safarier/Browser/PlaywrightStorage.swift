import WebKit

extension PlaywrightDriver {
    func rememberOrigin(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: true), components.host != nil else { return }
        components.scheme = scheme
        components.user = nil
        components.password = nil
        components.path = ""
        components.query = nil
        components.fragment = nil
        if components.port == (scheme == "https" ? 443 : 80) { components.port = nil }
        if let origin = components.string { origins.insert(origin) }
    }

    func storageState(includeDB: Bool) async throws -> Message {
        guard !storageScript.isEmpty else { throw Failure("Storage serializer unavailable") }
        let store = session.configuration.websiteDataStore
        let cookies: [Message] = await store.httpCookieStore.allCookies().map { cookie in
            let policy = cookie.sameSitePolicy
            let sameSite = policy == .sameSiteStrict ? "Strict" : policy == .sameSiteLax ? "Lax" : "None"
            return ["name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path,
                    "expires": cookie.expiresDate?.timeIntervalSince1970 ?? -1, "httpOnly": cookie.isHTTPOnly,
                    "secure": cookie.isSecure, "sameSite": sameSite]
        }
        // Give a local blank document the visited origin, without navigating to it.
        // Share only the managed data store, never the page's user scripts or extensions.
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        // This view never joins a window. Allow asynchronous IndexedDB callbacks
        // and their deadline to run after the blank document finishes loading.
        config.preferences.inactiveSchedulingPolicy = .none
        let reader = WKWebView(frame: .zero, configuration: config)
        let deadline = Date(timeIntervalSinceNow: 30)
        var states = [Message]()
        for origin in origins.sorted() {
            guard let base = URL(string: origin),
                  reader.loadHTMLString("<!doctype html><html></html>", baseURL: base) != nil else {
                throw Failure("Cannot initialize origin reader")
            }
            repeat {
                guard Date() < deadline else { throw Failure("Storage snapshot timeout") }
                try await Task.sleep(for: .milliseconds(15))
            } while reader.isLoading || reader.url?.scheme != base.scheme ||
                    reader.url?.host != base.host || reader.url?.port != base.port
            let source = """
            if (location.origin !== expected) throw new Error("Storage origin changed");
            const module = {};
            \(storageScript)
            const collector = new (module.exports.StorageScript())(false);
            let timer;
            try {
                return await Promise.race([
                    collector.collect(withDB).then(value => JSON.stringify(value)),
                    new Promise((_, reject) => {
                        timer = setTimeout(() => reject(new Error("Storage timeout")), budget);
                    })
                ]);
            } finally {
                clearTimeout(timer);
            }
            """
            guard let text = try await reader.callAsyncJavaScript(source,
                arguments: ["expected": origin, "withDB": includeDB, "budget": deadline.timeIntervalSinceNow * 1000], in: nil, contentWorld: .defaultClient) as? String,
                  var state = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Message,
                  let local = state["localStorage"] as? [Message] else { throw Failure("Storage snapshot failed") }
            if !local.isEmpty || !(state["indexedDB"] as? [Message] ?? []).isEmpty {
                state["origin"] = origin
                states.append(state)
            }
        }
        return ["cookies": cookies, "origins": states]
    }
}
