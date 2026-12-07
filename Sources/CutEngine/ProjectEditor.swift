import Foundation

/// Every edit as a pure change to a project. The app and the CLI both use these, and the app
/// wraps each call (or a whole group of them) in one undo step. A project can hold many clips;
/// each edit names the clip it is in.
public enum ProjectEditor {
    public typealias Analyses = [String: MediaAnalysis]

    /// Re-plans the whole edit: each clip's own cut, then the clips' lines in story order using the
    /// chosen take of every line said more than once.
    public static func replan(_ p: inout Project, _ an: Analyses) {
        let alt = TakeMatcher.alternateFindings(p)
        var planned: [String: [Clip]] = [:]
        var removed: [RemovedRange] = []
        for asset in p.storyOrder {
            guard let a = an[asset.id] else { continue }
            let plan = CutPlanner.plan(asset: asset, analysis: a,
                                       findings: (p.findings[asset.id] ?? []) + (alt[asset.id] ?? []),
                                       pacing: p.feel,
                                       manual: p.manualRemovals.filter { $0.assetId == asset.id },
                                       forceKeep: p.restored[asset.id] ?? [],
                                       splitPoints: p.splits[asset.id] ?? [])
            planned[asset.id] = plan.clips
            removed += plan.removed
        }
        if p.storyOrder.filter({ an[$0.id] != nil }).count <= 1 && p.takeGroups.isEmpty {
            // One clip: its own cut is the edit.
            p.clips = p.storyOrder.flatMap { planned[$0.id] ?? [] }
        } else {
            let slots = TakeMatcher.match(p, an, previous: p.takeGroups).slots
            p.clips = TakeMatcher.assemble(p, an, planned: planned, slots: slots)
        }
        p.clips = Multicam.apply(p.clips, p)
        p.clips = Project.applyMoves(p.clips, p.clipMoves)
        p.removed = removed
    }

    /// Finds lines said in several clips and picks a take for each. Keeps the editor's own picks.
    public static func matchTakes(_ p: inout Project, _ an: Analyses) {
        p.takeGroups = TakeMatcher.match(p, an, previous: p.takeGroups).groups
        replan(&p, an)
    }

    /// Uses another take of a line (the editor's pick, kept from now on).
    public static func useTake(_ p: inout Project, _ an: Analyses, group: String, take: Int) {
        guard let i = p.takeGroups.firstIndex(where: { $0.id == group }), take >= 0, take < p.takeGroups[i].takes.count else { return }
        p.takeGroups[i].chosen = take
        p.takeGroups[i].pinned = true
        p.takeGroups[i].reason = "Your pick"
        let t = p.takeGroups[i].takes[take]
        if let w = an[t.assetId]?.words { p.takeGroups[i].text = w[t.from...t.to].map(\.text).joined(separator: " ") }
        replan(&p, an)
    }

    public static func setPacing(_ p: inout Project, _ an: Analyses, _ pacing: Pacing) {
        p.pacing = pacing
        p.feelOverride = nil
        replan(&p, an)
    }

    /// Takes a source range of one clip out of the edit.
    public static func removeSource(_ p: inout Project, _ an: Analyses, asset: String, _ span: TimeSpan, note: String) {
        guard span.duration > 0 else { return }
        p.restored[asset] = CutPlanner.subtract(p.restored[asset] ?? [], span)
        p.manualRemovals.append(RemovedRange(id: UUID().uuidString, assetId: asset, span: span, reason: .manual, note: note))
        replan(&p, an)
    }

    /// Brings a source range of one clip back. An earlier cut that lies (mostly) inside the range is simply
    /// undone; if the range is a take not in use, that take is used instead; only what the automatic cut
    /// removed is forced back in, so pauses keep the pacing.
    public static func restoreSource(_ p: inout Project, _ an: Analyses, asset: String, _ span: TimeSpan) {
        guard span.duration > 0, let a = an[asset] else { return }
        p.manualRemovals = p.manualRemovals.flatMap { r -> [RemovedRange] in
            guard r.assetId == asset else { return [r] }
            let overlap = max(0, min(r.span.end, span.end) - max(r.span.start, span.start))
            if overlap >= 0.8 * r.span.duration { return [] }
            return CutPlanner.subtract([r.span], span).map { s in var c = r; c.span = s; c.id = UUID().uuidString; return c }
        }
        if let ws = words(in: span, a) {
            for gi in p.takeGroups.indices {
                if let ti = p.takeGroups[gi].takes.firstIndex(where: { $0.assetId == asset && $0.from <= ws.upperBound && ws.lowerBound <= $0.to }),
                   ti != p.takeGroups[gi].chosen {
                    p.takeGroups[gi].chosen = ti; p.takeGroups[gi].pinned = true; p.takeGroups[gi].reason = "Your pick"
                }
            }
        }
        replan(&p, an)
        let clips = p.clips
        if let ws = words(in: span, a), ws.allSatisfy({ isKept(a.words[$0], asset: asset, in: clips) }) { return }
        p.restored[asset, default: []].append(span)
        replan(&p, an)
    }

    public static func split(_ p: inout Project, _ an: Analyses, asset: String, atSource s: Double) {
        p.splits[asset, default: []].append(s)
        replan(&p, an)
    }

    /// Leaves a whole clip out of the edit, or puts it back.
    public static func setExcluded(_ p: inout Project, _ an: Analyses, asset: String, _ excluded: Bool) {
        if excluded { p.excluded.insert(asset) } else { p.excluded.remove(asset) }
        matchTakes(&p, an)
    }

    /// Sets the story order of the clips.
    public static func setOrder(_ p: inout Project, _ an: Analyses, _ ids: [String]) {
        p.order = ids
        matchTakes(&p, an)
    }

    /// Multicam: uses `angle` (an asset id of the group) for a stretch of the sound angle's source time,
    /// or hands that stretch back to the automatic choice when `angle` is nil.
    public static func setAngle(_ p: inout Project, _ an: Analyses, asset: String, _ span: TimeSpan, angle: String?) {
        guard span.duration > 0, let gi = p.multicam.firstIndex(where: { $0.audio == asset }) else { return }
        var g = p.multicam[gi]
        g.overrides = g.overrides.flatMap { o in CutPlanner.subtract([o.span], span).map { AngleOverride(span: $0, angle: o.angle) } }
        if let angle, g.angle(angle) != nil { g.overrides.append(AngleOverride(span: span, angle: angle)) }
        p.multicam[gi] = g
        replan(&p, an)
    }

    /// Multicam: takes the sound (and transcript) from another camera of the group. The new camera must be
    /// transcribed already. Every edit made so far moves over to the new camera's own time, so the cut stays
    /// the same; the automatic angle choice is redone by the caller (it needs the faces).
    public static func setSoundAngle(_ p: inout Project, _ an: Analyses, group: String, to angle: String, findings: [FlubDetector.Finding]) {
        guard let gi = p.multicam.firstIndex(where: { $0.id == group }), let new = p.multicam[gi].angle(angle),
              angle != p.multicam[gi].audio, an[angle]?.transcribed != false else { return }
        let old = p.multicam[gi].audio, d = new.offset          // new time = old time − d
        func move(_ s: TimeSpan) -> TimeSpan { TimeSpan(s.start - d, s.end - d) }
        p.manualRemovals = p.manualRemovals.map { r in
            guard r.assetId == old else { return r }
            var c = r; c.assetId = angle; c.span = move(r.span); return c
        }
        if let r = p.restored.removeValue(forKey: old) { p.restored[angle] = r.map(move) }
        if let s = p.splits.removeValue(forKey: old) { p.splits[angle] = s.map { $0 - d } }
        p.findings[angle] = findings
        p.order = p.order.map { $0 == old ? angle : $0 }
        var g = p.multicam[gi]
        g.audio = angle
        g.angles = g.angles.map { a in var b = a; b.offset = a.offset - d; return b }
        g.overrides = g.overrides.map { AngleOverride(span: move($0.span), angle: $0.angle) }
        g.auto = g.auto.map { AngleCut(at: $0.at - d, angle: $0.angle) }
        p.multicam[gi] = g
        matchTakes(&p, an)
    }

    // MARK: - Timeline (B-roll, cut styles, markers). None of these change the story's cut.

    /// Lays a B-roll shot over the story from a moment of the main footage, `length` seconds long.
    @discardableResult
    public static func addOverlay(_ p: inout Project, asset: String, srcIn: Double, length: Double,
                                  anchorAsset: String, anchorSource: Double) -> String? {
        guard let m = p.asset(asset), length > 0.1 else { return nil }
        let s = max(0, min(srcIn, m.duration - 0.1))
        let o = Overlay(assetId: asset, srcIn: s, srcOut: min(m.duration, s + length), anchorAsset: anchorAsset, anchorSource: anchorSource)
        p.overlays.append(o)
        return o.id
    }

    public static func removeOverlay(_ p: inout Project, id: String) { p.overlays.removeAll { $0.id == id } }

    /// Moves a B-roll shot to start at a new moment of the main footage.
    // MARK: Graphics (Stage 6). Pinned like B-roll; they don't change the edit, so no replan.

    @discardableResult
    public static func addGraphic(_ p: inout Project, _ g: Graphic) -> String {
        var g = g
        g.duration = max(0.5, min(30, g.duration))
        p.graphics.append(g)
        return g.id
    }

    public static func updateGraphic(_ p: inout Project, id: String, _ change: (inout Graphic) -> Void) {
        guard let i = p.graphics.firstIndex(where: { $0.id == id }) else { return }
        change(&p.graphics[i])
        p.graphics[i].duration = max(0.5, min(30, p.graphics[i].duration))
    }

    public static func removeGraphic(_ p: inout Project, id: String) {
        p.graphics.removeAll { $0.id == id }
    }

    public static func moveOverlay(_ p: inout Project, id: String, anchorAsset: String, anchorSource: Double) {
        guard let i = p.overlays.firstIndex(where: { $0.id == id }) else { return }
        p.overlays[i].anchorAsset = anchorAsset; p.overlays[i].anchorSource = anchorSource
    }

    /// Sets how the cut where clip `i` starts plays: a dissolve (seconds, 0 = straight cut) and/or the sound
    /// leading (J-cut, > 0) or trailing (L-cut, < 0) the picture. Nil leaves that part as it is.
    public static func setCutStyle(_ p: inout Project, at i: Int, dissolve: Double? = nil, audioLead: Double? = nil) {
        guard i > 0, i < p.clips.count else { return }
        let c = p.clips[i]
        var st = p.style(at: i) ?? CutStyle(assetId: c.assetId, at: c.srcIn)
        p.cutStyles.removeAll { $0.assetId == c.assetId && abs($0.at - c.srcIn) < 0.3 }
        st.at = c.srcIn
        if let d = dissolve { st.dissolve = max(0, min(3, d)) }
        if let l = audioLead { st.audioLead = max(-3, min(3, l)) }
        if st.dissolve > 0 || st.audioLead != 0 { p.cutStyles.append(st) }
    }

    public static func addMarker(_ p: inout Project, asset: String, source: Double, note: String) {
        p.markers.append(Marker(assetId: asset, source: source, note: note))
    }

    /// Story order from the camera: timecode where both clips have it, otherwise file name.
    public static func defaultOrder(_ media: [MediaAsset]) -> [String] {
        media.sorted { x, y in
            if let a = x.startTimecodeFrames, let b = y.startTimecodeFrames, a != b { return a < b }
            return x.fileName.localizedStandardCompare(y.fileName) == .orderedAscending
        }.map(\.id)
    }

    /// The source range to cut for a run of words. Whisper's word edges lag into the next word after a
    /// pause, so each edge goes into the nearest measured pause when there is one close by; only inside
    /// continuous speech does it fall back to the quietest moment between the words.
    public static func removalSpan(_ a: MediaAnalysis, _ r: ClosedRange<Int>, assetDuration: Double, pacing: Feel = Pacing.tight.feel) -> TimeSpan {
        let w = a.words
        let i = r.lowerBound, j = r.upperBound
        let start: Double = i == 0 ? 0 : edge(a, after: i - 1, keepSide: .before, pacing: pacing)
        let end: Double = j + 1 >= w.count ? assetDuration : edge(a, after: j, keepSide: .after, pacing: pacing)
        return TimeSpan(start, max(start, end))
    }

    enum Side { case before, after }

    /// The cut point between word k and word k+1. `keepSide` is the side that stays in the edit.
    static func edge(_ a: MediaAnalysis, after k: Int, keepSide: Side, pacing: Feel) -> Double {
        let w = a.words
        let b = (w[k].end + w[k + 1].start) / 2
        var gaps: [TimeSpan] = []
        for n in 1..<max(1, a.speech.count) where a.speech[n].start > a.speech[n - 1].end {
            gaps.append(TimeSpan(a.speech[n - 1].end, a.speech[n].start))
        }
        func mid(_ x: Int) -> Double { (w[x].start + w[x].end) / 2 }
        // Only a pause that sits between these two words: snapping to one past a neighbouring word would cut
        // (or keep) the wrong words.
        let lo = mid(k), hi = mid(k + 1)
        func dist(_ g: TimeSpan) -> Double { b < g.start ? g.start - b : b > g.end ? b - g.end : 0 }
        if let g = gaps.filter({ $0.end > lo && $0.start < hi }).min(by: { dist($0) < dist($1) }), dist(g) <= 0.45 {
            let t = keepSide == .before ? min(g.start + pacing.tail, (g.start + g.end) / 2)
                                        : max(g.end - pacing.lead, (g.start + g.end) / 2)
            return min(max(t, lo), hi)
        }
        return quietest(a, from: max(mid(k), w[k].end - 0.15), to: min(mid(k + 1), w[k + 1].start + 0.12))
    }

    /// Quietest point of the loudness envelope in [from, to] (the middle of the quietest stretch).
    static func quietest(_ a: MediaAnalysis, from: Double, to: Double) -> Double {
        guard to > from, !a.envelope.isEmpty else { return (from + to) / 2 }
        let lo = max(0, Int(from / a.hop)), hi = min(a.envelope.count - 1, Int(to / a.hop))
        guard lo <= hi else { return (from + to) / 2 }
        let minV = a.envelope[lo...hi].min()!
        var bestLen = 0, bestMid = lo, runStart = -1
        for k in lo...(hi + 1) {
            let quiet = k <= hi && a.envelope[k] <= minV + 1
            if quiet && runStart < 0 { runStart = k }
            if !quiet && runStart >= 0 {
                if k - runStart > bestLen { bestLen = k - runStart; bestMid = (runStart + k - 1) / 2 }
                runStart = -1
            }
        }
        return Double(bestMid) * a.hop + a.hop / 2
    }

    /// The source range to bring back for a run of words: the words plus the pacing's room either side,
    /// edges in the pauses (the mirror image of a cut), so a restore puts back exactly what a cut took.
    public static func restoreSpan(_ a: MediaAnalysis, _ r: ClosedRange<Int>, assetDuration: Double, pacing: Feel = Pacing.tight.feel) -> TimeSpan {
        let i = r.lowerBound, j = r.upperBound
        let start = i == 0 ? 0 : edge(a, after: i - 1, keepSide: .after, pacing: pacing)
        let end = j + 1 >= a.words.count ? assetDuration : edge(a, after: j, keepSide: .before, pacing: pacing)
        return TimeSpan(start, max(start, end))
    }

    public static func removeWords(_ p: inout Project, _ an: Analyses, asset: String, _ r: ClosedRange<Int>, note: String? = nil) {
        guard let m = p.asset(asset), let a = an[asset], r.lowerBound >= 0, r.upperBound < a.words.count else { return }
        let text = a.words[r].map(\.text).joined(separator: " ")
        removeSource(&p, an, asset: asset, removalSpan(a, r, assetDuration: m.duration, pacing: p.feel), note: note ?? "“\(text)”")
    }

    public static func restoreWords(_ p: inout Project, _ an: Analyses, asset: String, _ r: ClosedRange<Int>) {
        guard let m = p.asset(asset), let a = an[asset], r.lowerBound >= 0, r.upperBound < a.words.count else { return }
        restoreSource(&p, an, asset: asset, restoreSpan(a, r, assetDuration: m.duration, pacing: p.feel))
    }

    public static func isKept(_ w: Word, asset: String, in clips: [Clip]) -> Bool {
        let mid = (w.start + w.end) / 2
        return clips.contains { $0.assetId == asset && mid >= $0.srcIn && mid < $0.srcOut }
    }

    /// Word indices whose middle falls inside a source span.
    public static func words(in span: TimeSpan, _ a: MediaAnalysis) -> ClosedRange<Int>? {
        let idx = a.words.indices.filter { span.contains((a.words[$0].start + a.words[$0].end) / 2) }
        guard let f = idx.first, let l = idx.last else { return nil }
        return f...l
    }
}

/// All the words of a project, numbered across clips in story order — how the AI and the transcript
/// refer to words when there is more than one clip.
public struct StoryWords {
    public struct Entry { public var assetId: String; public var local: Int; public var word: Word }
    public let entries: [Entry]
    public let start: [String: Int]

    public init(_ p: Project, _ an: [String: MediaAnalysis]) {
        var e: [Entry] = [], s: [String: Int] = [:]
        for m in p.storyOrder {
            guard let a = an[m.id] else { continue }
            s[m.id] = e.count
            e += a.words.enumerated().map { Entry(assetId: m.id, local: $0.offset, word: $0.element) }
        }
        entries = e; start = s
    }

    public func global(_ assetId: String, _ local: Int) -> Int? { start[assetId].map { $0 + local } }

    /// A global range, split into each clip's own word range.
    public func split(_ r: ClosedRange<Int>) -> [(assetId: String, range: ClosedRange<Int>)] {
        guard r.lowerBound >= 0, r.upperBound < entries.count else { return [] }
        var out: [(String, ClosedRange<Int>)] = []
        var i = r.lowerBound
        while i <= r.upperBound {
            let id = entries[i].assetId
            var j = i
            while j + 1 <= r.upperBound && entries[j + 1].assetId == id { j += 1 }
            out.append((id, entries[i].local...entries[j].local))
            i = j + 1
        }
        return out
    }
}
