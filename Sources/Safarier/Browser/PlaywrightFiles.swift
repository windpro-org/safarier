import WebKit

@MainActor
final class ManagedDownload: NSObject, WKDownloadDelegate {
    let target: URL
    let download: WKDownload
    let deadline = Date(timeIntervalSinceNow: 120)
    static let limit = 256 * 1024 * 1024
    var onStart: ((String) -> Void)?
    var failure: String?
    var finished = false

    init(_ download: WKDownload, target: URL) {
        self.download = download
        self.target = target
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        onStart?(suggestedFilename)
        onStart = nil
        if response.expectedContentLength > Self.limit {
            failure = "Download exceeds 256 MiB"
            return nil
        }
        return target
    }

    func downloadDidFinish(_ download: WKDownload) { finished = true }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if failure == nil { failure = "WebKit download failed" }
        onStart?(download.originalRequest?.url?.lastPathComponent ?? "download")
        onStart = nil
    }

    func cancel() async {
        if !finished && failure == nil {
            failure = "Download canceled"
            _ = await download.cancel()
        }
    }
}

extension PlaywrightDriver {
    func captureDownload(_ tab: BrowserWindowController, _ download: WKDownload) -> Bool {
        guard let root = fileRoot else { return false }
        let owner = pageID(tab).map(downloadPages.contains) == true ? tab : (tab.managedOpener ?? tab)
        guard let id = pageID(owner), downloadPages.contains(id) else { return false }
        let guid = "artifact@" + UUID().uuidString
        let item = ManagedDownload(download, target: root.appendingPathComponent(guid))
        downloads[guid] = item
        item.onStart = { [weak self, weak item] name in
            guard let self, let item else { return }
            guard self.downloads[guid] != nil, self.pageID(owner) == id else {
                self.downloads[guid] = nil
                Task { await item.cancel() }
                return
            }
            self.create("Artifact", guid, ["absolutePath": item.target.path], parent: "context")
            self.event("page@" + id, "download", ["artifact": self.ref(guid),
                "url": item.download.originalRequest?.url?.absoluteString ?? "", "suggestedFilename": name])
        }
        download.delegate = item
        if owner !== tab {
            // Do not leave an uncommitted blank tab behind a target=_blank attachment.
            Task { @MainActor [weak tab] in
                if tab?.managedOpener === owner { tab?.window.close() }
            }
        }
        return true
    }

    func artifact(_ item: ManagedDownload, guid: String, method: String) async throws -> Message {
        switch method {
        case "pathAfterFinished", "failure":
            while !item.finished && item.failure == nil {
                if Date() >= item.deadline || item.download.progress.completedUnitCount > ManagedDownload.limit {
                    await item.cancel()
                    throw Failure("Download timeout or size limit exceeded")
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            if method == "failure" { return item.failure.map { ["error": $0] } ?? [:] }
            if let failure = item.failure { throw Failure(failure) }
            return ["value": item.target.path]
        case "cancel", "delete":
            await item.cancel()
            if method == "delete" {
                if FileManager.default.fileExists(atPath: item.target.path) {
                    try FileManager.default.removeItem(at: item.target)
                }
                downloads[guid] = nil
                event(guid, "__dispose__")
            }
            return [:]
        default: throw Failure("Unsupported artifact method")
        }
    }

    // The worker deletes its staging directory as soon as setInputFiles returns.
    // Keep a separate copy in its private session directory for deferred WebKit reads.
    func chooseFiles(_ view: WKWebView, paths: [String], selector: String,
                     strict: Bool, deadline: Date) async throws {
        let key = ObjectIdentifier(view)
        guard let root = fileRoot, choices[key] == nil, !paths.isEmpty else { throw Failure("File picker unavailable") }
        let folder = root.appendingPathComponent(UUID().uuidString)
        var accepted = false
        var reserved = 0
        defer {
            choices[key] = nil
            if !accepted {
                retainedUploadBytes -= reserved
                try? FileManager.default.removeItem(at: folder)
            }
        }
        let urls = try paths.enumerated().map { index, path -> URL in
            let source = URL(fileURLWithPath: path)
            let attrs = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
                  let size = attrs.fileSize, size <= ManagedDownload.limit else { throw Failure("Invalid upload") }
            guard size <= 512 * 1024 * 1024 - retainedUploadBytes else {
                throw Failure("Managed upload copies exceed 512 MiB for this session")
            }
            retainedUploadBytes += size
            reserved += size
            let directory = folder.appendingPathComponent(String(index))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: target)
            return target
        }
        guard Date() < deadline else { throw Failure("Upload timeout") }
        choices[key] = urls
        let query: Message = ["selector": selector, "strict": strict]
        // Capture the native change before a component clears or unmounts the input.
        // The selected File can outlive its DOM node and still needs its backing bytes.
        let delivered = try await queryPage(view, query, """
            const field = el && lib.retarget(el, 'follow-label');
            if (!(field instanceof HTMLInputElement) || field.type !== 'file' || field.webkitdirectory ||
                (count > 1 && !field.multiple)) throw new Error('Invalid file input');
            let timer, changed;
            try {
                return await new Promise(resolve => {
                    changed = event => { if (event.isTrusted) resolve(true); };
                    field.addEventListener('change', changed, true);
                    timer = setTimeout(() => resolve(false), budget);
                    field.showPicker();
                });
            } finally {
                field.removeEventListener('change', changed, true);
                clearTimeout(timer);
            }
            """, extra: ["count": urls.count, "budget": min(deadline.timeIntervalSinceNow * 1000, Double(Int32.max))])
        guard delivered as? Bool == true, choices[key] == nil else { throw Failure("File selection timeout") }
        accepted = true
    }

    func chosenFiles(_ view: WKWebView, frame: WKFrameInfo) -> [URL]? {
        guard frame.isMainFrame, frame.webView === view else { return nil }
        return choices.removeValue(forKey: ObjectIdentifier(view))
    }
}
