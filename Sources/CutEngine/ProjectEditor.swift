import Foundation

/// Every edit as a pure change to a project. The app and the CLI both use these, and the app
/// wraps each call (or a whole group of them) in one undo step.
public enum ProjectEditor {
    /// Re-plans the cut from the analysis plus every decision the editor has made.
    public static func replan(_ p: inout Project, _ a: MediaAnalysis) {
        guard let asset = p.media.first else { return }
        let plan = CutPlanner.plan(asset: asset, analysis: a, findings: p.findings[asset.id] ?? [], pacing: p.pacing,
                                   manual: p.manualRemovals, forceKeep: p.restoredSpans, splitPoints: p.splitPoints)
        p.clips = plan.clips
        p.removed = plan.removed
    }

    public static func setPacing(_ p: inout Project, _ a: MediaAnalysis, _ pacing: Pacing) {
        p.pacing = pacing
        replan(&p, a)
    }

    /// Takes a source range out of the edit.
    public static func removeSource(_ p: inout Project, _ a: MediaAnalysis, _ span: TimeSpan, note: String) {
        guard let asset = p.media.first, span.duration > 0 else { return }
        p.restoredSpans = CutPlanner.subtract(p.restoredSpans, span)
        p.manualRemovals.append(RemovedRange(id: UUID().uuidString, assetId: asset.id, span: span, reason: .manual, note: note))
        replan(&p, a)
    }

    /// Brings a source range back into the edit. An earlier cut that lies (mostly) inside the range is
    /// simply undone; only what the automatic cut removed is forced back in, so pauses keep the pacing.
    public static func restoreSource(_ p: inout Project, _ a: MediaAnalysis, _ span: TimeSpan) {
        guard span.duration > 0 else { return }
        p.manualRemovals = p.manualRemovals.flatMap { r -> [RemovedRange] in
            let overlap = max(0, min(r.span.end, span.end) - max(r.span.start, span.start))
            if overlap >= 0.8 * r.span.duration { return [] }
            return CutPlanner.subtract([r.span], span).map { s in var c = r; c.span = s; c.id = UUID().uuidString; return c }
        }
        replan(&p, a)
        let clips = p.clips
        if let ws = words(in: span, a), ws.allSatisfy({ isKept(a.words[$0], in: clips) }) { return }
        p.restoredSpans.append(span)
        replan(&p, a)
    }

    public static func split(_ p: inout Project, _ a: MediaAnalysis, atSource s: Double) {
        p.splitPoints.append(s)
        replan(&p, a)
    }

    /// The source range to cut for a run of words. Whisper's word edges lag into the next word after a
    /// pause, so each edge goes into the nearest measured pause when there is one close by; only inside
    /// continuous speech does it fall back to the quietest moment between the words.
    public static func removalSpan(_ a: MediaAnalysis, _ r: ClosedRange<Int>, assetDuration: Double, pacing: Pacing = .tight) -> TimeSpan {
        let w = a.words
        let i = r.lowerBound, j = r.upperBound
        let start: Double = i == 0 ? 0 : edge(a, after: i - 1, keepSide: .before, pacing: pacing)
        let end: Double = j + 1 >= w.count ? assetDuration : edge(a, after: j, keepSide: .after, pacing: pacing)
        return TimeSpan(start, max(start, end))
    }

    enum Side { case before, after }

    /// The cut point between word k and word k+1. `keepSide` is the side that stays in the edit.
    static func edge(_ a: MediaAnalysis, after k: Int, keepSide: Side, pacing: Pacing) -> Double {
        let w = a.words
        let b = (w[k].end + w[k + 1].start) / 2
        // Pauses between measured sound.
        var gaps: [TimeSpan] = []
        for n in 1..<max(1, a.speech.count) where a.speech[n].start > a.speech[n - 1].end {
            gaps.append(TimeSpan(a.speech[n - 1].end, a.speech[n].start))
        }
        func dist(_ g: TimeSpan) -> Double { b < g.start ? g.start - b : b > g.end ? b - g.end : 0 }
        if let g = gaps.min(by: { dist($0) < dist($1) }), dist(g) <= 0.45 {
            // Keep a little room tone on the side that stays, never more than half the pause.
            return keepSide == .before ? min(g.start + pacing.tail, (g.start + g.end) / 2)
                                       : max(g.end - pacing.lead, (g.start + g.end) / 2)
        }
        func mid(_ x: Int) -> Double { (w[x].start + w[x].end) / 2 }
        return quietest(a, from: max(mid(k), w[k].end - 0.15), to: min(mid(k + 1), w[k + 1].start + 0.12))
    }

    /// Quietest point of the loudness envelope in [from, to] (the middle of the quietest stretch).
    static func quietest(_ a: MediaAnalysis, from: Double, to: Double) -> Double {
        guard to > from, !a.envelope.isEmpty else { return (from + to) / 2 }
        let lo = max(0, Int(from / a.hop)), hi = min(a.envelope.count - 1, Int(to / a.hop))
        guard lo <= hi else { return (from + to) / 2 }
        let minV = a.envelope[lo...hi].min()!
        // Every frame within 1 dB of the minimum counts as quiet; take the middle of the longest such run.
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
    public static func restoreSpan(_ a: MediaAnalysis, _ r: ClosedRange<Int>, assetDuration: Double, pacing: Pacing = .tight) -> TimeSpan {
        let i = r.lowerBound, j = r.upperBound
        let start = i == 0 ? 0 : edge(a, after: i - 1, keepSide: .after, pacing: pacing)
        let end = j + 1 >= a.words.count ? assetDuration : edge(a, after: j, keepSide: .before, pacing: pacing)
        return TimeSpan(start, max(start, end))
    }

    public static func removeWords(_ p: inout Project, _ a: MediaAnalysis, _ r: ClosedRange<Int>, note: String? = nil) {
        guard let asset = p.media.first, r.lowerBound >= 0, r.upperBound < a.words.count else { return }
        let text = a.words[r].map(\.text).joined(separator: " ")
        removeSource(&p, a, removalSpan(a, r, assetDuration: asset.duration, pacing: p.pacing), note: note ?? "“\(text)”")
    }

    public static func restoreWords(_ p: inout Project, _ a: MediaAnalysis, _ r: ClosedRange<Int>) {
        guard let asset = p.media.first, r.lowerBound >= 0, r.upperBound < a.words.count else { return }
        restoreSource(&p, a, restoreSpan(a, r, assetDuration: asset.duration, pacing: p.pacing))
    }

    public static func isKept(_ w: Word, in clips: [Clip]) -> Bool {
        let mid = (w.start + w.end) / 2
        return clips.contains { mid >= $0.srcIn && mid < $0.srcOut }
    }

    /// Word indices whose middle falls inside a source span.
    public static func words(in span: TimeSpan, _ a: MediaAnalysis) -> ClosedRange<Int>? {
        let idx = a.words.indices.filter { span.contains((a.words[$0].start + a.words[$0].end) / 2) }
        guard let f = idx.first, let l = idx.last else { return nil }
        return f...l
    }
}
