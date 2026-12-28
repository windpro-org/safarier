import WebKit

extension PlaywrightDriver {
    // A constructed stylesheet is scoped to this capture. No DOM nodes or user scripts.
    private static let prepareCapture = """
    const saved = {animations:[], x:scrollX, y:scrollY, scroll:p.fullPage};
    globalThis[token] = saved;
    const css = [p.style, p.caret !== 'initial' && '* { caret-color:transparent !important }']
        .filter(Boolean).join('\\n');
    if (css) {
        saved.sheet = new CSSStyleSheet();
        saved.sheet.replaceSync(css);
        document.adoptedStyleSheets.push(saved.sheet);
    }
    if (p.animations === 'disabled') {
        for (const animation of document.getAnimations()) {
            if (animation.playState !== 'running') continue;
            const duration = animation.effect?.getComputedTiming().endTime;
            if (Number.isFinite(duration)) animation.finish();
            else {
                saved.animations.push([animation, animation.currentTime]);
                animation.pause();
                animation.currentTime = 0;
            }
        }
    }
    const root = document.documentElement;
    saved.measure = () => {
        const masks = (p.mask || []).flatMap(m => query(m.selector).map(el => {
            const b = el.getBoundingClientRect();
            return [b.left,b.top,b.width,b.height];
        }));
        return {x:scrollX, y:scrollY, masks};
    };
    const canvas = new OffscreenCanvas(1,1).getContext('2d');
    const color = p.maskColor || '#ff00ff';
    if (!CSS.supports('color',color)) throw new Error('Invalid mask color');
    canvas.fillStyle = color;
    canvas.fillRect(0,0,1,1);
    return {metrics:[innerWidth,innerHeight,root.scrollWidth,root.scrollHeight,devicePixelRatio],
            rgba:Array.from(canvas.getImageData(0,0,1,1).data)};
    """

    private static let restoreCapture = """
    const saved = globalThis[token];
    if (saved) {
        delete globalThis[token];
        if (saved.scroll) scrollTo({left:saved.x,top:saved.y,behavior:'instant'});
        if (saved.sheet) document.adoptedStyleSheets = document.adoptedStyleSheets.filter(s => s !== saved.sheet);
        for (const [animation,time] of saved.animations) {
            animation.currentTime = time;
            animation.play();
        }
    }
    """

    func screenshot(_ view: WKWebView, _ p: Message, _ deadline: Date) async throws -> Message {
        let token = UUID().uuidString
        let background = view.underPageBackgroundColor
        defer { view.underPageBackgroundColor = background }
        if p["omitBackground"] as? Bool == true { view.underPageBackgroundColor = .clear }
        let result: Message
        do {
            let info = try await queryPage(view, p, Self.prepareCapture, extra: ["token": token])
            guard let info = info as? Message else { throw Failure("Cannot measure page") }
            result = try await capture(view, p, info, token, deadline)
        } catch {
            _ = try? await view.callAsyncJavaScript(Self.restoreCapture, arguments: ["token": token],
                                                   in: nil, contentWorld: .defaultClient)
            throw error
        }
        _ = try await view.callAsyncJavaScript(Self.restoreCapture, arguments: ["token": token],
                                              in: nil, contentWorld: .defaultClient)
        if Date() > deadline { throw Failure("Screenshot timeout") }
        return result
    }

    private func capture(_ view: WKWebView, _ p: Message, _ info: Message, _ token: String,
                         _ deadline: Date) async throws -> Message {
        guard let m = info["metrics"] as? [Double], m.count == 5,
              let color = info["rgba"] as? [Double], color.count == 4
        else { throw Failure("Invalid snapshot geometry") }
        let full = p["fullPage"] as? Bool == true
        var document = CGRect(x: 0, y: 0, width: full ? m[2] : m[0], height: full ? m[3] : m[1])
        if let clip = p["clip"] as? [String: Double] {
            guard let x = clip["x"], let y = clip["y"], let w = clip["width"], let h = clip["height"],
                  w > 0, h > 0 else { throw Failure("Invalid screenshot clip") }
            document = document.intersection(CGRect(x: x, y: y, width: w, height: h))
        }
        let masked = (p["mask"] as? [Any])?.isEmpty == false
        let scale = p["scale"] as? String == "css" ? 1 : m[4]
        let w = ceil(document.width * scale), h = ceil(document.height * scale)
        guard w > 0, h > 0, w * h <= 32_000_000 else { throw Failure("Invalid screenshot dimensions") }
        let jpeg = p["type"] as? String == "jpeg"
        let quality = p["quality"] as? Double ?? 80
        guard (0...100).contains(quality), jpeg || p["quality"] == nil else { throw Failure("Invalid JPEG quality") }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              m[0] > 0, m[1] > 0 else { throw Failure("Snapshot failed") }
        // WebKit may give blank pixels for offscreen content. Capture only visible
        // tiles, accounting for clamped offsets at the bottom/right of the document.
        for y in stride(from: document.minY, to: document.maxY, by: m[1]) {
            for x in stride(from: document.minX, to: document.maxX, by: m[0]) {
                guard Date() < deadline else { throw Failure("Screenshot timeout") }
                let tile = CGRect(x: x, y: y, width: m[0], height: m[1]).intersection(document)
                var visible = tile
                var masks = [[Double]]()
                if full || masked {
                    // Fixed and sticky elements move relative to the document as we scroll.
                    let geometry = try await view.callAsyncJavaScript("""
                        const saved = globalThis[token];
                        if (!saved) throw new Error('Page changed during screenshot');
                        if (saved.scroll) scrollTo({left:x,top:y,behavior:'instant'});
                        const sample = saved.measure();
                        saved.before = JSON.stringify(sample);
                        return sample;
                        """, arguments: ["x": x, "y": y, "token": token], in: nil, contentWorld: .defaultClient)
                    guard let sample = geometry as? Message, let left = sample["x"] as? Double,
                          let top = sample["y"] as? Double, let boxes = sample["masks"] as? [[Double]] else {
                        throw Failure("Invalid screenshot geometry")
                    }
                    masks = boxes
                    if full { visible = tile.offsetBy(dx: -left, dy: -top) }
                    guard CGRect(x: -1, y: -1, width: m[0]+2, height: m[1]+2).contains(visible) else {
                        throw Failure("Cannot reach screenshot tile")
                    }
                }
                let config = WKSnapshotConfiguration()
                config.rect = visible.applying(CGAffineTransform(scaleX: view.pageZoom, y: view.pageZoom))
                config.snapshotWidth = NSNumber(value: tile.width * scale / (view.window?.backingScaleFactor ?? 1))
                let snapshot = try await view.takeSnapshot(configuration: config)
                guard let image = snapshot.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    throw Failure("Snapshot failed")
                }
                let destination = CGRect(x: (tile.minX-document.minX)*scale, y: (document.maxY-tile.maxY)*scale,
                                         width: tile.width*scale, height: tile.height*scale)
                ctx.draw(image, in: destination)
                guard masked else { continue }
                let stable = try await view.callAsyncJavaScript("""
                    const saved = globalThis[token];
                    return !!saved && saved.before === JSON.stringify(saved.measure());
                    """, arguments: ["token": token], in: nil, contentWorld: .defaultClient)
                guard stable as? Bool == true else { throw Failure("Mask moved during screenshot") }
                ctx.setFillColor(red: color[0]/255, green: color[1]/255, blue: color[2]/255, alpha: color[3]/255)
                for b in masks {
                    guard b.count == 4 else { throw Failure("Invalid mask geometry") }
                    let box = CGRect(x: b[0], y: b[1], width: b[2], height: b[3]).intersection(visible)
                    if box.isEmpty { continue }
                    let mask = CGRect(x: destination.minX + (box.minX-visible.minX)*scale,
                                      y: destination.maxY - (box.maxY-visible.minY)*scale,
                                      width: box.width*scale, height: box.height*scale)
                    // Snapshot resampling can blend an edge into the adjacent output pixel.
                    ctx.fill(mask.integral.insetBy(dx: -1, dy: -1).intersection(destination.integral))
                }
            }
        }
        guard let output = ctx.makeImage(), let data = NSBitmapImageRep(cgImage: output)
            .representation(using: jpeg ? .jpeg : .png, properties: [.compressionFactor: quality/100])
        else { throw Failure("Snapshot encoding failed") }
        return ["binary": data.base64EncodedString()]
    }
}
