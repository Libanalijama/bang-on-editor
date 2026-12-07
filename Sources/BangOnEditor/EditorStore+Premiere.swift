import AppKit
import CutEngine
import SwiftUI

enum EditTool: String { case select, razor }

/// What ⌘C last copied from the timeline.
enum TimelineClipboard { case overlay(Overlay), sound(SoundClip), graphic(Graphic) }

/// Premiere-style editing: moving clips on V1, razor, ripple trims, in/out extract, item trims, copy/paste, effects.
extension EditorStore {
    // MARK: Times on the timeline

    /// Where each story clip starts.
    var clipStarts: [Double] {
        var t = 0.0
        return clips.map { c in defer { t += c.duration }; return t }
    }

    /// Cuts, the playhead, marks and item edges a drag can snap to.
    func snapPoints(excluding id: String? = nil) -> [Double] {
        guard let p = project else { return [] }
        var pts = clipStarts + [p.duration, currentTime]
        if let i = markIn { pts.append(i) }
        if let o = markOut { pts.append(o) }
        for (o, s) in p.placedOverlays where o.id != id { pts += [s, s + o.duration] }
        for (g, s) in p.placedGraphics where g.id != id { pts += [s, s + g.duration] }
        for (so, s) in p.placedSounds where so.id != id { pts += [s, s + so.duration] }
        return pts
    }

    /// t moved onto the nearest snap point within 8 px (when snapping is on).
    func snapped(_ t: Double, excluding id: String? = nil) -> Double {
        guard snapping else { return t }
        let reach = 8 / zoom
        let best = snapPoints(excluding: id).min { abs($0 - t) < abs($1 - t) }
        if let b = best, abs(b - t) <= reach { return b }
        return t
    }

    // MARK: V1: move, razor, ripple trims

    /// Moves a story clip so it plays before the clip now at `index` (clips.count = to the end).
    func moveStoryClip(_ id: String, toIndex index: Int) {
        guard let p = project, let from = p.clips.firstIndex(where: { $0.id == id }) else { return }
        guard index != from, index != from + 1 else { return }
        let c = p.clips[from]
        var rest = p.clips; rest.remove(at: from)
        let target = index > from ? index - 1 : index
        let before = target < rest.count ? rest[target] : nil
        let move = ClipMove(asset: c.assetId, source: (c.srcIn + c.srcOut) / 2,
                            beforeAsset: before?.assetId, beforeSource: before.map { ($0.srcIn + $0.srcOut) / 2 })
        change("Moved the clip. ⌘Z to undo.") { q, an in
            q.clipMoves.append(move)
            ProjectEditor.replan(&q, an)
        }
        selectedClipID = nil
    }

    /// Razor: a cut at time t on V1 (or through the B-roll shot under it when that lane was clicked).
    func split(at t: Double) {
        guard let p = project, let loc = p.locate(t) else { return }
        let c = p.clips[loc.index]
        let fd = p.asset(c.assetId)?.frameDuration ?? frame
        guard loc.source > c.srcIn + fd, loc.source < c.srcOut - fd else { status = "Too close to an edit to cut there"; return }
        change("Cut at \(formatTime(t, fps: fps)). ⌘Z to undo.") { ProjectEditor.split(&$0, $1, asset: c.assetId, atSource: loc.source) }
    }

    func splitOverlay(_ id: String, at t: Double) {
        guard let p = project, let (o, s) = p.placedOverlays.first(where: { $0.overlay.id == id }), t > s + 0.1, t < s + o.duration - 0.1,
              let loc = p.locate(t) else { return }
        let c = p.clips[loc.index]
        change("Cut the B-roll. ⌘Z to undo.") { q, _ in
            guard let i = q.overlays.firstIndex(where: { $0.id == id }) else { return }
            var b = q.overlays[i]
            b.id = UUID().uuidString
            b.srcIn = o.srcIn + (t - s)
            b.anchorAsset = c.assetId; b.anchorSource = loc.source
            q.overlays[i].srcOut = b.srcIn
            q.overlays.insert(b, at: i + 1)
        }
    }

    /// Q: ripple-trims the clip under the playhead from its start up to the playhead. W: from the playhead to its end.
    func rippleTrim(toPlayhead start: Bool) {
        guard let p = project, let loc = p.locate(currentTime) else { return }
        let c = p.clips[loc.index]
        let span = start ? TimeSpan(c.srcIn, loc.source) : TimeSpan(loc.source, c.srcOut)
        guard span.duration > 0.02 else { return }
        let begin = clipStarts[loc.index]
        removeSource(asset: c.assetId, span, note: start ? "Ripple trim (Q)" : "Ripple trim (W)")
        if start { seek(begin) }
    }

    /// ; or ': takes out the marked range (In to Out) and closes the gap.
    func extractMarked() {
        guard let p = project, let a = markIn, let b = markOut, b - a > 0.02 else { status = "Mark an In (I) and an Out (O) first"; return }
        var spans: [(String, TimeSpan)] = []
        var t = 0.0
        for c in p.clips {
            let s = max(a, t), e = min(b, t + c.duration)
            if e - s > 0.01 { spans.append((c.assetId, TimeSpan(c.srcIn + (s - t), c.srcIn + (e - t)))) }
            t += c.duration
        }
        guard !spans.isEmpty else { return }
        change(String(format: "Extracted %.2fs. ⌘Z to undo.", b - a)) { q, an in
            for (asset, span) in spans { ProjectEditor.removeSource(&q, an, asset: asset, span, note: "Extracted (In/Out)") }
        }
        markIn = nil; markOut = nil
        seek(a)
    }

    // MARK: Items on V2, G and A2: trim their edges

    /// Changes where a B-roll shot, graphic or sound starts or ends (delta in timeline seconds).
    func trimItem(_ id: String, leftEdge: Bool, delta: Double) {
        guard var p = project, abs(delta) > 1e-3 else { return }
        if let i = p.overlays.firstIndex(where: { $0.id == id }), let m = p.asset(p.overlays[i].assetId),
           let s = p.placedOverlays.first(where: { $0.overlay.id == id })?.start {
            var o = p.overlays[i]
            if leftEdge {
                let d = max(-o.srcIn, min(delta, o.duration - 0.2))
                guard let loc = p.locate(max(0, s + d)) else { return }
                o.srcIn += d; o.anchorAsset = p.clips[loc.index].assetId; o.anchorSource = loc.source
            } else { o.srcOut = max(o.srcIn + 0.2, min(m.duration, o.srcOut + delta)) }
            checkpoint(); p.overlays[i] = o; project = p
            afterEdit("B-roll trimmed. ⌘Z to undo."); return
        }
        if let i = p.sounds.firstIndex(where: { $0.id == id }), let s = p.placedSounds.first(where: { $0.sound.id == id })?.start {
            var so = p.sounds[i]
            if leftEdge {
                let d = max(-so.srcIn, min(delta, so.duration - 0.1))
                guard let loc = p.locate(max(0, s + d)) else { return }
                so.srcIn += d; so.duration -= d; so.anchorAsset = p.clips[loc.index].assetId; so.anchorSource = loc.source
            } else { so.duration = max(0.1, so.duration + delta) }
            graphicsChange("Sound trimmed. ⌘Z to undo.") { $0.sounds[i] = so }; return
        }
        if let i = p.graphics.firstIndex(where: { $0.id == id }) {
            // Its start is part of its animation; the end can be pulled either way. Past the end of its render, the
            // last frame holds (no new design needed).
            guard !leftEdge else { status = "Drag the graphic to move it; its start is part of its animation."; return }
            let was = p.graphics[i].duration
            let len = max(0.3, min(120, was + delta))
            graphicsChange(len < was ? "Graphic shortened. ⌘Z to undo." : "Graphic made longer: it holds before its exit. ⌘Z to undo.") { $0.graphics[i].duration = len }
        }
    }

    // MARK: Copy and paste

    func copySelection() {
        guard let p = project else { return }
        if let id = selectedOverlayID, let o = p.overlays.first(where: { $0.id == id }) { clipboard = .overlay(o); status = "Copied B-roll" }
        else if let id = selectedSoundID, let s = p.sounds.first(where: { $0.id == id }) { clipboard = .sound(s); status = "Copied sound" }
        else if let g = selectedGraphic { clipboard = .graphic(g); status = "Copied graphic" }
    }

    func pasteAtPlayhead() {
        guard let cb = clipboard, var p = project, let loc = p.locate(currentTime), let dir = projectDir else { return }
        let c = p.clips[loc.index]
        checkpoint()
        switch cb {
        case .overlay(var o):
            o.id = UUID().uuidString; o.anchorAsset = c.assetId; o.anchorSource = loc.source
            p.overlays.append(o); selectedOverlayID = o.id
        case .sound(var s):
            s.id = UUID().uuidString; s.anchorAsset = c.assetId; s.anchorSource = loc.source
            p.sounds.append(s); selectedSoundID = s.id
        case .graphic(var g):
            let old = GraphicStudio.folder(dir, g.id)
            g.id = "g" + UUID().uuidString.prefix(8).lowercased()
            let new = GraphicStudio.folder(dir, g.id)
            try? FileManager.default.copyItem(atPath: old, toPath: new)
            g.movie = g.movie?.replacingOccurrences(of: old, with: new)
            g.anchorAsset = c.assetId; g.anchorSource = loc.source
            p.graphics.append(g); selectedGraphicID = g.id
        }
        project = p
        afterEdit("Pasted at the playhead. ⌘Z to undo.")
    }

    // MARK: Effects and transitions

    /// Applies a look to the selected B-roll shot, or to the story clip selected (or under the playhead).
    func applyEffect(_ name: String?) {
        guard let p = project else { return }
        let label = name.flatMap { ClipEffect.labels[$0] } ?? "No effect"
        if let id = selectedOverlayID, let i = p.overlays.firstIndex(where: { $0.id == id }) {
            change("\(label) on the B-roll. ⌘Z to undo.") { q, _ in q.overlays[i].effect = name }; return
        }
        let c = selectedClipID.flatMap { id in p.clips.first { $0.id == id } } ?? p.locate(currentTime).map { p.clips[$0.index] }
        guard let c else { return }
        change("\(label) on the clip. ⌘Z to undo.") { q, _ in
            q.clipFX.removeAll { $0.asset == c.assetId && $0.source >= c.srcIn - 1e-6 && $0.source < c.srcOut }
            if let name { q.clipFX.append(ClipFX(asset: c.assetId, source: (c.srcIn + c.srcOut) / 2, effect: name)) }
        }
    }

    /// Puts a transition on the cut nearest the playhead ("dissolve" is a real cross dissolve; the others are drawn).
    func applyTransition(_ kind: String) {
        guard let i = nearestCut, let p = project else { status = "Transitions go on a cut: move the playhead near one"; return }
        if kind == "dissolve" {
            change("Cross dissolve (0.5 s). ⌘Z to undo.") { q, _ in ProjectEditor.setCutStyle(&q, at: i, dissolve: 0.5) }; return
        }
        let c = p.clips[i]
        let names = ["dip": "Dip to Black", "flash": "Dip to White", "whip": "Whip Pan", "glitch": "Glitch"]
        change("\(names[kind] ?? kind) on the cut. ⌘Z to undo.") { q, _ in
            q.transitions.removeAll { $0.assetId == c.assetId && abs($0.source - c.srcIn) < 0.05 }
            q.transitions.append(Transition(kind: kind, assetId: c.assetId, source: c.srcIn, duration: kind == "dip" ? 0.6 : 0.3))
        }
    }

    /// An effect or transition dropped on the timeline at time t (on V1 or V2).
    func drop(_ item: String, at t: Double, onBroll: Bool) {
        guard let p = project else { return }
        if item.hasPrefix("tr:") { seek(t); applyTransition(String(item.dropFirst(3))); return }
        guard item.hasPrefix("fx:") else { return }
        let name = String(item.dropFirst(3))
        selectedOverlayID = nil; selectedClipID = nil; selectedGraphicID = nil; selectedSoundID = nil
        if onBroll, let o = p.placedOverlays.last(where: { t >= $0.start && t < $0.start + $0.overlay.duration }) {
            selectedOverlayID = o.overlay.id
        } else if let loc = p.locate(t) { selectedClipID = p.clips[loc.index].id }
        applyEffect(name == "none" ? nil : name)
    }

    // MARK: AI

    /// One click: the AI makes the first full edit of everything imported.
    func autoEdit() {
        sendChat("Auto-edit this whole shoot: tighten the pacing, cut retakes and flubs, lay the B-roll clips where what they show matches what is said, add graphics in one house style (explainer cards with layout card for lists, numbers and comparisons; a name super the first time someone is introduced; a hook graphic in the first seconds), punch-ins, plain subtitles, whooshes on graphic entrances and quiet music if there is some.")
    }

    func zoomToFit() {
        guard duration > 0 else { return }
        zoom = max(4, min(800, Double(timelineWidth - 60) / duration))
    }
}
