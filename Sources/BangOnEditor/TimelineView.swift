import AppKit
import CutEngine
import SwiftUI

/// The timeline: ruler, picture track, sound track with waveform, playhead.
/// Click to move the playhead, click a clip to select it, drag a clip's edge to trim (ripple).
struct TimelineView: View {
    @ObservedObject var store: EditorStore
    @State private var drag: DragMode?

    enum DragMode { case scrub, trim(clipID: String, left: Bool, startX: CGFloat), overlay(id: String, start: Double, startX: CGFloat, lane: Lane) }
    enum Lane { case broll, graphic, sound }
    @State private var overlayShift: (id: String, dx: CGFloat)?

    static let ruler: CGFloat = 24
    static let video: CGFloat = 58
    static let audio: CGFloat = 58
    static let gap: CGFloat = 4
    static let broll: CGFloat = 26          // V2 lane above the story
    static let gfx: CGFloat = 22            // graphics lane above B-roll
    static let sfx: CGFloat = 22            // A2: music and effects under the dialogue
    static var brollTop: CGFloat { ruler + gfx + gap }
    static var videoTop: CGFloat { brollTop + broll + gap }
    static let leftPad: CGFloat = 12
    static var soundTop: CGFloat { videoTop + video + gap + audio + gap }
    static var height: CGFloat { soundTop + sfx + 10 }

    var body: some View {
        GeometryReader { geo in
            ScrollView(.horizontal, showsIndicators: true) {
                let width = max(geo.size.width, CGFloat(store.duration * store.zoom) + 160)
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in draw(ctx, size) }
                        .frame(width: width, height: Self.height)
                        .contentShape(Rectangle())
                        .gesture(dragGesture)
                    // Playhead on top, drawn separately so it moves without redrawing the waveform.
                    Rectangle().fill(Color.red)
                        .frame(width: 2, height: Self.height)
                        .offset(x: x(store.currentTime) - 1)
                        .allowsHitTesting(false)
                }
                .frame(width: width, height: Self.height, alignment: .topLeading)
            }
        }
        .frame(height: Self.height + 14)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    func x(_ t: Double) -> CGFloat { Self.leftPad + CGFloat(t * store.zoom) }
    func t(_ x: CGFloat) -> Double { Double(x - Self.leftPad) / store.zoom }

    // MARK: Drawing

    func draw(_ ctx: GraphicsContext, _ size: CGSize) {
        let clips = store.clips
        let fps = store.fps
        // Ruler ticks, spaced to stay readable at any zoom.
        let steps: [Double] = [0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300]
        let major = steps.first { $0 * store.zoom >= 80 } ?? 600
        var tick = 0.0
        while x(tick) < size.width {
            let px = x(tick)
            ctx.stroke(Path { $0.move(to: CGPoint(x: px, y: 14)); $0.addLine(to: CGPoint(x: px, y: Self.ruler)) },
                       with: .color(.secondary), lineWidth: 1)
            ctx.draw(Text(formatTime(tick, fps: fps)).font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary),
                     at: CGPoint(x: px + 3, y: 7), anchor: .leading)
            tick += major
        }

        var start = 0.0
        let gY = Self.ruler
        let bY = Self.brollTop
        let vY = Self.videoTop
        let aY = vY + Self.video + Self.gap
        for (i, c) in clips.enumerated() {
            let analysis = store.analyses[c.assetId]
            let x0 = x(start), x1 = x(start + c.duration)
            let selected = c.id == store.selectedClipID
            let vRect = CGRect(x: x0, y: vY, width: max(1, x1 - x0 - 1), height: Self.video)
            let aRect = CGRect(x: x0, y: aY, width: max(1, x1 - x0 - 1), height: Self.audio)
            // Multicam: each camera has its own colour.
            let angleNo = store.project?.group(of: c.assetId)?.number(c.videoAsset)
            let palette: [(Double, Double, Double)] = [(0.22, 0.36, 0.72), (0.52, 0.30, 0.70), (0.13, 0.52, 0.56), (0.66, 0.40, 0.18)]
            let base = palette[((angleNo ?? 1) - 1) % palette.count]
            let vColor = selected ? Color(red: min(1, base.0 + 0.14), green: min(1, base.1 + 0.19), blue: min(1, base.2 + 0.26))
                                  : Color(red: base.0, green: base.1, blue: base.2)
            ctx.fill(Path(roundedRect: vRect, cornerRadius: 4), with: .color(vColor))
            ctx.fill(Path(roundedRect: aRect, cornerRadius: 4), with: .color(selected ? Color(red: 0.22, green: 0.62, blue: 0.42) : Color(red: 0.13, green: 0.42, blue: 0.29)))

            // Clip label: first words of what's said in it.
            if vRect.width > 40, let a = analysis {
                let words = a.words.filter { let m = ($0.start + $0.end) / 2; return m >= c.srcIn && m < c.srcOut }.prefix(8)
                let said = words.isEmpty ? "Clip \(i + 1)" : words.map(\.text).joined(separator: " ")
                let label = angleNo.map { "Cam \($0) · " + said } ?? said
                var inner = ctx
                inner.clip(to: Path(vRect.insetBy(dx: 5, dy: 0)))
                inner.draw(Text(label).font(.system(size: 11, weight: .medium)).foregroundColor(.white),
                           at: CGPoint(x: x0 + 6, y: vY + 14), anchor: .leading)
                inner.draw(Text(formatTime(c.duration)).font(.system(size: 9, design: .monospaced)).foregroundColor(.white.opacity(0.7)),
                           at: CGPoint(x: x0 + 6, y: vY + Self.video - 11), anchor: .leading)
            }

            // Waveform from the measured loudness.
            if let a = analysis, aRect.width > 2 {
                var path = Path()
                let mid = aRect.midY
                let stepPx: CGFloat = 2
                var px = aRect.minX
                while px < aRect.maxX {
                    let s = c.srcIn + Double(px - x0) / store.zoom
                    let e = s + Double(stepPx) / store.zoom
                    let db = AudioAnalysis.peakDb(a.envelope, TimeSpan(s, max(e, s + a.hop)))
                    let norm = CGFloat(max(0, min(1, (db + 72) / 66)))
                    let h = max(0.5, norm * (Self.audio / 2 - 4))
                    path.addRect(CGRect(x: px, y: mid - h, width: stepPx * 0.7, height: h * 2))
                    px += stepPx
                }
                ctx.fill(path, with: .color(.white.opacity(0.75)))
            }

            // Edit point marker; a change of source clip gets a thicker mark.
            if i > 0 && clips[i - 1].assetId != c.assetId {
                ctx.stroke(Path { $0.move(to: CGPoint(x: x0, y: vY - 4)); $0.addLine(to: CGPoint(x: x0, y: aY + Self.audio)) },
                           with: .color(.orange), lineWidth: 2.5)
            } else if i > 0 && abs(clips[i - 1].srcOut - c.srcIn) < 1e-6 {
                // Camera change only: the sound runs straight on, so mark the picture row alone.
                ctx.stroke(Path { $0.move(to: CGPoint(x: x0, y: vY)); $0.addLine(to: CGPoint(x: x0, y: vY + Self.video)) },
                           with: .color(.white.opacity(0.9)), lineWidth: 1.5)
            } else if i > 0 {
                ctx.stroke(Path { $0.move(to: CGPoint(x: x0, y: vY)); $0.addLine(to: CGPoint(x: x0, y: aY + Self.audio)) },
                           with: .color(.yellow.opacity(0.8)), lineWidth: 1)
            }
            start += c.duration
        }
        // V2: B-roll, pinned to the story.
        for (o, s) in store.project?.placedOverlays ?? [] {
            let dx = overlayShift?.id == o.id ? overlayShift!.dx : 0
            let r = CGRect(x: x(s) + dx, y: bY + 2, width: max(4, CGFloat(o.duration) * CGFloat(store.zoom) - 1), height: Self.broll - 4)
            let sel = o.id == store.selectedOverlayID
            ctx.fill(Path(roundedRect: r, cornerRadius: 4), with: .color(sel ? Color(red: 0.95, green: 0.62, blue: 0.2) : Color(red: 0.72, green: 0.45, blue: 0.14)))
            var inner = ctx
            inner.clip(to: Path(r.insetBy(dx: 4, dy: 0)))
            inner.draw(Text(store.project?.asset(o.assetId)?.fileName ?? "B-roll").font(.system(size: 10, weight: .medium)).foregroundColor(.white),
                       at: CGPoint(x: r.minX + 5, y: r.midY), anchor: .leading)
        }
        // Graphics lane.
        for (gr, s) in store.project?.placedGraphics ?? [] {
            let dx = overlayShift?.id == gr.id ? overlayShift!.dx : 0
            let r = CGRect(x: x(s) + dx, y: gY + 2, width: max(4, CGFloat(gr.duration) * CGFloat(store.zoom) - 1), height: Self.gfx - 4)
            let sel = gr.id == store.selectedGraphicID
            let step = store.graphicSteps[gr.id]
            let base: Color = gr.status == .failed && step == nil ? Color(red: 0.75, green: 0.2, blue: 0.25)
                : (gr.status == .ready && step == nil) ? Color(red: 0.5, green: 0.3, blue: 0.8) : Color(red: 0.35, green: 0.3, blue: 0.45)
            ctx.fill(Path(roundedRect: r, cornerRadius: 4), with: .color(base.opacity(sel ? 1 : 0.85)))
            if sel { ctx.stroke(Path(roundedRect: r, cornerRadius: 4), with: .color(.white), lineWidth: 1.5) }
            if step != nil || gr.status != .ready {
                ctx.stroke(Path(roundedRect: r, cornerRadius: 4), with: .color(.white.opacity(0.6)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            var inner = ctx
            inner.clip(to: Path(r.insetBy(dx: 4, dy: 0)))
            if store.staleGraphics.contains(gr.id) && step == nil {
                ctx.fill(Path(ellipseIn: CGRect(x: r.maxX - 10, y: r.minY + 3, width: 7, height: 7)), with: .color(.yellow))
            }
            let tag = step.map { " · \($0)…" } ?? (gr.status == .failed ? " · failed" : gr.status == .ready ? (gr.version > 1 ? " · v\(gr.version)" : "") : " · stopped")
            inner.draw(Text(gr.label + tag).font(.system(size: 10, weight: .medium)).foregroundColor(.white),
                       at: CGPoint(x: r.minX + 5, y: r.midY), anchor: .leading)
        }
        // Dissolves (a bow-tie on the cut) and J/L cuts (the sound's own edge on A1).
        var cutAt = 0.0
        for (i, c) in clips.enumerated() {
            if i > 0, let st = store.project?.style(at: i) {
                let px = x(cutAt)
                if st.dissolve > 0 {
                    let w = CGFloat(st.dissolve) * CGFloat(store.zoom) / 2
                    ctx.fill(Path { p in
                        p.move(to: CGPoint(x: px - w, y: vY)); p.addLine(to: CGPoint(x: px + w, y: vY + Self.video))
                        p.addLine(to: CGPoint(x: px + w, y: vY)); p.addLine(to: CGPoint(x: px - w, y: vY + Self.video)); p.closeSubpath()
                    }, with: .color(.white.opacity(0.35)))
                }
                if st.audioLead != 0 {
                    let ax = x(cutAt - st.audioLead)
                    ctx.stroke(Path { $0.move(to: CGPoint(x: ax, y: aY)); $0.addLine(to: CGPoint(x: ax, y: aY + Self.audio)) },
                               with: .color(.cyan), lineWidth: 2.5)
                    ctx.stroke(Path { $0.move(to: CGPoint(x: px, y: aY + Self.audio / 2)); $0.addLine(to: CGPoint(x: ax, y: aY + Self.audio / 2)) },
                               with: .color(.cyan), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                }
            }
            cutAt += c.duration
        }
        // Zooms: a thin bar along the top of V1 where the picture is punched in (brighter = tighter).
        if let p = store.project, !p.punches.isEmpty {
            let placed = p.placedPunches
            for (k, z) in placed.enumerated() where z.punch.zoom > 1.001 {
                let end = k + 1 < placed.count ? placed[k + 1].start : p.duration
                let r = CGRect(x: x(z.start), y: Self.videoTop, width: max(2, CGFloat(end - z.start) * CGFloat(store.zoom)), height: 3)
                ctx.fill(Path(r), with: .color(.yellow.opacity(min(1, 0.35 + (z.punch.zoom - 1) * 2.5))))
            }
        }
        // A2: music and effects.
        let sY = Self.soundTop
        for (so, s) in store.project?.placedSounds ?? [] {
            let dx = overlayShift?.id == so.id ? overlayShift!.dx : 0
            let len = min(so.duration, store.duration - s)
            let r = CGRect(x: x(s) + dx, y: sY + 2, width: max(4, CGFloat(len) * CGFloat(store.zoom) - 1), height: Self.sfx - 4)
            let sel = so.id == store.selectedSoundID
            let base = so.kind == .music ? Color(red: 0.15, green: 0.55, blue: 0.45) : Color(red: 0.8, green: 0.5, blue: 0.15)
            ctx.fill(Path(roundedRect: r, cornerRadius: 4), with: .color(base.opacity(sel ? 1 : 0.8)))
            if sel { ctx.stroke(Path(roundedRect: r, cornerRadius: 4), with: .color(.white), lineWidth: 1.5) }
            var inner = ctx
            inner.clip(to: Path(r.insetBy(dx: 4, dy: 0)))
            inner.draw(Text((so.kind == .music ? "♪ " : "◆ ") + so.name).font(.system(size: 10, weight: .medium)).foregroundColor(.white),
                       at: CGPoint(x: r.minX + 5, y: r.midY), anchor: .leading)
        }
        // Markers: a flag on the ruler.
        for m in store.project?.markers ?? [] {
            guard let at = store.project?.timelineTime(asset: m.assetId, source: m.source) else { continue }
            let px = x(at)
            ctx.fill(Path { p in p.move(to: CGPoint(x: px, y: 2)); p.addLine(to: CGPoint(x: px + 9, y: 7)); p.addLine(to: CGPoint(x: px, y: 12)); p.closeSubpath() }, with: .color(.red))
            ctx.stroke(Path { $0.move(to: CGPoint(x: px, y: 2)); $0.addLine(to: CGPoint(x: px, y: Self.ruler)) }, with: .color(.red), lineWidth: 1)
            ctx.draw(Text(m.note).font(.system(size: 9)).foregroundColor(.red), at: CGPoint(x: px + 11, y: 7), anchor: .leading)
        }
        // Track labels
        ctx.draw(Text("G").font(.system(size: 9, weight: .bold)).foregroundColor(.white.opacity(0.5)), at: CGPoint(x: 2, y: gY + 6), anchor: .leading)
        ctx.draw(Text("V2").font(.system(size: 9, weight: .bold)).foregroundColor(.white.opacity(0.5)), at: CGPoint(x: 2, y: bY + 6), anchor: .leading)
        ctx.draw(Text("V1").font(.system(size: 9, weight: .bold)).foregroundColor(.white.opacity(0.5)), at: CGPoint(x: 2, y: vY + 6), anchor: .leading)
        ctx.draw(Text("A1").font(.system(size: 9, weight: .bold)).foregroundColor(.white.opacity(0.5)), at: CGPoint(x: 2, y: aY + 6), anchor: .leading)
        ctx.draw(Text("A2").font(.system(size: 9, weight: .bold)).foregroundColor(.white.opacity(0.5)), at: CGPoint(x: 2, y: sY + 6), anchor: .leading)
    }

    // MARK: Interaction

    var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                if drag == nil { drag = beginDrag(at: g.startLocation) }
                switch drag {
                case .scrub:
                    store.player.pause()
                    store.seek(t(g.location.x))
                case .trim(let id, let left, let sx):
                    store.trimPreview(clipID: id, leftEdge: left, delta: Double(g.location.x - sx) / store.zoom)
                case .overlay(let id, _, let sx, _):
                    overlayShift = (id, g.location.x - sx)
                case .none: break
                }
            }
            .onEnded { g in
                if case .trim(let id, _, _) = drag { store.commitTrim(clipID: id) }
                else if case .overlay(let id, let s, let sx, let lane) = drag {
                    overlayShift = nil
                    let to = s + Double(g.location.x - sx) / store.zoom
                    if abs(g.location.x - sx) >= 3 {
                        switch lane {
                        case .graphic: store.moveGraphic(id, to: to)
                        case .broll: store.moveOverlay(id, to: to)
                        case .sound: store.moveSound(id, to: to)
                        }
                    }
                }
                else if case .scrub = drag, abs(g.translation.width) < 3, g.startLocation.y > Self.ruler {
                    // A click on a clip selects it.
                    store.selectedClipID = g.startLocation.y > Self.videoTop ? clipID(at: g.startLocation.x) : nil
                    store.selectedOverlayID = nil
                    store.selectedGraphicID = nil
                    store.selectedSoundID = nil
                    store.selectedWords = nil
                }
                drag = nil
            }
    }

    func clipID(at px: CGFloat) -> String? {
        let time = t(px)
        var start = 0.0
        for c in store.clips {
            if time >= start && time < start + c.duration { return c.id }
            start += c.duration
        }
        return nil
    }

    func beginDrag(at p: CGPoint) -> DragMode {
        guard p.y > Self.ruler else { return .scrub }
        // V2 lane: grab a B-roll shot to select and move it.
        if p.y < Self.brollTop {
            let time = t(p.x)
            if let (gr, s) = store.project?.placedGraphics.last(where: { time >= $0.start && time < $0.start + $0.graphic.duration }) {
                store.selectedGraphicID = gr.id
                store.selectedOverlayID = nil; store.selectedClipID = nil; store.selectedSoundID = nil
                return .overlay(id: gr.id, start: s, startX: p.x, lane: .graphic)
            }
            return .scrub
        }
        if p.y < Self.videoTop {
            let time = t(p.x)
            if let (o, s) = store.project?.placedOverlays.last(where: { time >= $0.start && time < $0.start + $0.overlay.duration }) {
                store.selectedOverlayID = o.id
                store.selectedClipID = nil; store.selectedGraphicID = nil; store.selectedSoundID = nil
                return .overlay(id: o.id, start: s, startX: p.x, lane: .broll)
            }
            return .scrub
        }
        // A2: grab a sound to select and move it.
        if p.y >= Self.soundTop {
            let time = t(p.x)
            if let (so, s) = store.project?.placedSounds.last(where: { time >= $0.start && time < $0.start + $0.sound.duration }) {
                store.selectedSoundID = so.id
                store.selectedOverlayID = nil; store.selectedClipID = nil; store.selectedGraphicID = nil
                return .overlay(id: so.id, start: s, startX: p.x, lane: .sound)
            }
            return .scrub
        }
        // Grab an edge within 6 px.
        var start = 0.0
        for c in store.clips {
            let x0 = x(start), x1 = x(start + c.duration)
            if abs(p.x - x0) <= 6 && p.x >= x0 - 1 { return .trim(clipID: c.id, left: true, startX: p.x) }
            if abs(p.x - x1) <= 6 && p.x <= x1 + 1 { return .trim(clipID: c.id, left: false, startX: p.x) }
            start += c.duration
        }
        return .scrub
    }
}
