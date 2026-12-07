import AppKit
import CutEngine
import SwiftUI
import WebKit

/// Graphics played live from their own HyperFrames files, in step with the playhead: a change to a
/// graphic's text, colours, position or size shows at once, with no render. Export renders them properly.
struct LiveGraphicsLayer: NSViewRepresentable {
    @ObservedObject var store: EditorStore
    /// The rectangle the video is drawn in, inside this view.
    var videoRect: CGRect

    func makeNSView(context: Context) -> NSView {
        let v = PassThroughView()
        v.wantsLayer = true
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        context.coordinator.update(in: v, store: store, rect: videoRect)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class PassThroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override var isFlipped: Bool { true }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var views: [String: WKWebView] = [:]
        var stamps: [String: Date] = [:]
        var lastCheck: [String: Date] = [:]
        var lastT: [ObjectIdentifier: Double] = [:]
        var timer: Timer?
        var graphicsDir: String?
        let handler = GraphicFiles()
        lazy var runtime: WKUserScript? = {
            guard let p = GraphicStudio.runtimeScript(), let js = try? String(contentsOfFile: p, encoding: .utf8) else { return nil }
            return WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        }()

        func update(in host: NSView, store: EditorStore, rect: CGRect) {
            guard let p = store.project, let dir = store.projectDir, runtime != nil else { clear(); return }
            handler.root = dir + "/graphics"
            graphicsDir = dir
            if timer == nil {
                // Files changed by hand or by the designer show even while the playhead stands still.
                timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let d = self.graphicsDir else { return }
                        for (id, web) in self.views where !web.isHidden { self.reloadIfChanged(id, web, dir: d) }
                    }
                }
            }
            let t = store.currentTime
            let live = store.liveGraphicIDs
            var visible = Set<String>()
            for (g, start) in p.placedGraphics where live.contains(g.id) && t >= start && t < start + g.duration {
                visible.insert(g.id)
                let web = views[g.id] ?? make(g.id, in: host)
                let size = p.graphicSize
                let k = min(rect.width / size.width, rect.height / size.height)
                // The page is laid out at the graphic's own size and zoomed to the picture; nudges move and grow it.
                let n = g.nudge ?? Graphic.Nudge()
                let w = size.width * k * n.scale, h = size.height * k * n.scale
                let frame = CGRect(x: rect.midX - w / 2 + n.x * rect.width, y: rect.midY - h / 2 + n.y * rect.height, width: w, height: h)
                if web.frame != frame { web.frame = frame }
                if abs(web.pageZoom - k * n.scale) > 1e-3 { web.pageZoom = k * n.scale }
                web.isHidden = false
                reloadIfChanged(g.id, web, dir: dir)
                var local = max(0, t - start)
                // Made longer than its render: hold before the exit, as the export does.
                if let mv = g.movie, let len = GraphicHold.length(mv), g.duration > len + 0.04 {
                    local = GraphicHold.renderTime(local, shown: g.duration, render: len, hold: GraphicHold.holdPoint(mv))
                }
                lastT[ObjectIdentifier(web)] = local
                web.evaluateJavaScript("window.__player && window.__player.renderSeek(\(local))", completionHandler: nil)
            }
            for (id, web) in views where !visible.contains(id) { web.isHidden = true }
            // Graphics that are gone for good.
            for id in views.keys where !p.graphics.contains(where: { $0.id == id }) { views[id]?.removeFromSuperview(); views[id] = nil }
        }

        func make(_ id: String, in host: NSView) -> WKWebView {
            let cfg = WKWebViewConfiguration()
            cfg.setURLSchemeHandler(handler, forURLScheme: "bangon")
            if let runtime { cfg.userContentController.addUserScript(runtime) }
            cfg.mediaTypesRequiringUserActionForPlayback = .all
            let web = WKWebView(frame: .zero, configuration: cfg)
            web.setValue(false, forKey: "drawsBackground")
            web.navigationDelegate = self
            web.isInspectable = true
            web.load(URLRequest(url: URL(string: "bangon://\(id)/index.html")!))
            host.addSubview(web)
            views[id] = web
            return web
        }

        /// Hand changes and the designer's work in progress show as soon as the files change (checked once a second).
        func reloadIfChanged(_ id: String, _ web: WKWebView, dir: String) {
            if let last = lastCheck[id], Date().timeIntervalSince(last) < 1 { return }
            lastCheck[id] = Date()
            let files = [dir + "/graphics/\(id)/index.html", dir + "/graphics/\(id)/compositions"]
            let newest = files.compactMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }.max() ?? .distantPast
            var sub = newest
            if let names = try? FileManager.default.contentsOfDirectory(atPath: files[1]) {
                for n in names { if let d = try? FileManager.default.attributesOfItem(atPath: files[1] + "/" + n)[.modificationDate] as? Date { sub = max(sub, d) } }
            }
            if let s = stamps[id], sub > s { web.reload() }
            stamps[id] = sub
        }

        /// After a (re)load the player comes up a moment later: show the frame at the playhead as soon as it does.
        nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            MainActor.assumeIsolated {
                let t = lastT[ObjectIdentifier(webView)] ?? 0
                webView.evaluateJavaScript("(function s(n){ if (window.__player && window.__playerReady) window.__player.renderSeek(\(t)); else if (n < 100) setTimeout(function(){ s(n+1) }, 30); })(0)", completionHandler: nil)
            }
        }

        func clear() { views.values.forEach { $0.removeFromSuperview() }; views = [:] }
    }
}

/// Serves a project's graphics folders to the web views as bangon://<graphic id>/<file>.
final class GraphicFiles: NSObject, WKURLSchemeHandler {
    var root = ""

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let id = url.host else { task.didFailWithError(URLError(.badURL)); return }
        let rel = url.path.isEmpty || url.path == "/" ? "/index.html" : url.path
        let path = (root + "/" + id + rel).replacingOccurrences(of: "//", with: "/")
        // Never outside the graphic's own folder.
        let base = URL(fileURLWithPath: root + "/" + id).standardizedFileURL.path
        guard URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(base), let data = FileManager.default.contents(atPath: path) else {
            task.didReceive(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
            task.didFinish(); return
        }
        let types = ["html": "text/html", "js": "text/javascript", "css": "text/css", "json": "application/json", "svg": "image/svg+xml",
                     "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "webp": "image/webp", "gif": "image/gif",
                     "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf", "mp4": "video/mp4", "mov": "video/quicktime"]
        let mime = types[(path as NSString).pathExtension.lowercased()] ?? "application/octet-stream"
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": mime, "Content-Length": "\(data.count)", "Access-Control-Allow-Origin": "*"])!)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// Plain subtitles drawn over the preview exactly as the export burns them in (same font, size and place).
struct SubtitleOverlay: View {
    @ObservedObject var store: EditorStore
    var videoRect: CGRect

    var body: some View {
        if let st = store.project?.subtitles, let cue = store.subtitleCues.first(where: { store.currentTime >= $0.start && store.currentTime < $0.end }) {
            let font = Subtitles.font(videoRect.height, size: st.size)
            Text(cue.text)
                .font(Font(font))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .shadow(color: .black.opacity(0.85), radius: max(2, font.pointSize * 0.12), x: 0, y: max(1, font.pointSize * 0.04))
                .frame(width: videoRect.width * 0.8)
                .fixedSize(horizontal: false, vertical: true)
                // Its bottom sits st.bottom of the frame's height above the bottom, like the export.
                .frame(width: videoRect.width, height: videoRect.height * (1 - st.bottom), alignment: .bottom)
                .position(x: videoRect.midX, y: videoRect.minY + videoRect.height * (1 - st.bottom) / 2)
                .allowsHitTesting(false)
        }
    }
}
