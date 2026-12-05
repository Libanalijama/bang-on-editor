import Foundation

/// Turns the audio map, the transcript and the flub findings into an edit:
/// clips to keep, and every removed range with its reason.
public enum CutPlanner {
    public struct Plan {
        public var clips: [Clip]
        public var removed: [RemovedRange]
        public var hardJoins: [Double]   // source times where a cut had to fall inside continuous speech
    }

    struct Piece {
        var span: TimeSpan
        var keep: Bool
        var finding: Int?   // index into findings if removed for a flub
        var hasWords = true
    }

    public static func plan(asset: MediaAsset, analysis: MediaAnalysis, findings: [FlubDetector.Finding], pacing: Pacing) -> Plan {
        plan(asset: asset, analysis: analysis, findings: findings, pacing: pacing.feel)
    }

    public static func plan(asset: MediaAsset, analysis: MediaAnalysis, findings: [FlubDetector.Finding],
                            pacing: Feel, manual: [RemovedRange] = [], forceKeep: [TimeSpan] = [], splitPoints: [Double] = []) -> Plan {
        let words = analysis.words
        var removedBy = [Int?](repeating: nil, count: words.count)
        for (fi, f) in findings.enumerated() { for w in f.from...f.to where w < words.count { removedBy[w] = fi } }

        // 1. Split the audio into pieces of sound, each kept or removed.
        var pieces: [Piece] = []
        var hardJoins: [Double] = []
        for span in analysis.speech {
            let inside = words.indices.filter { span.contains((words[$0].start + words[$0].end) / 2) }
            if inside.isEmpty { pieces.append(Piece(span: span, keep: true, finding: nil, hasWords: false)); continue }
            var cur = span.start
            var curKeep = removedBy[inside[0]] == nil
            var curFinding = removedBy[inside[0]]
            for k in 1..<max(1, inside.count) where inside.count > 1 {
                let a = inside[k - 1], b = inside[k]
                let keepB = removedBy[b] == nil
                if keepB != curKeep || removedBy[b] != curFinding {
                    let boundary = quietestPoint(analysis, around: (words[a].end + words[b].start) / 2, radius: 0.08)
                    pieces.append(Piece(span: TimeSpan(cur, boundary), keep: curKeep, finding: curFinding))
                    hardJoins.append(boundary)
                    cur = boundary; curKeep = keepB; curFinding = removedBy[b]
                }
            }
            pieces.append(Piece(span: TimeSpan(cur, span.end), keep: curKeep, finding: curFinding))
        }

        // 2. Sounds with no words (breaths, lip smacks, room noise) only stay when they sit inside kept speech.
        for i in pieces.indices where !pieces[i].hasWords {
            let prevKept = pieces[..<i].last(where: { $0.hasWords })
            let nextKept = pieces[(i + 1)...].first(where: { $0.hasWords })
            let nearPrev = prevKept.map { $0.keep && pieces[i].span.start - $0.span.end <= pacing.maxPause } ?? false
            let nearNext = nextKept.map { $0.keep && $0.span.start - pieces[i].span.end <= pacing.maxPause } ?? false
            pieces[i].keep = nearPrev && nearNext
        }

        // 3. Merge kept sound into regions, cutting long pauses down and dropping removed sound.
        let fd = asset.frameDuration
        var regions: [TimeSpan] = []
        var lastKeptIdx: Int? = nil
        for (i, p) in pieces.enumerated() where p.keep {
            if let li = lastKeptIdx, var r = regions.last {
                let prev = pieces[li]
                let removedBetween = pieces[(li + 1)..<i].contains { !$0.keep && $0.finding != nil }
                let gap = p.span.start - prev.span.end
                let prevHard = hardJoins.contains(prev.span.end)
                let nextHard = hardJoins.contains(p.span.start)
                if !removedBetween && gap <= pacing.maxPause {
                    r.end = p.span.end; regions[regions.count - 1] = r
                } else {
                    let cutStart = prevHard ? prev.span.end : prev.span.end + pacing.tail
                    let cutEnd = nextHard ? p.span.start : p.span.start - pacing.lead
                    if cutEnd - cutStart < 0.10 && !removedBetween {
                        r.end = p.span.end; regions[regions.count - 1] = r
                    } else {
                        r.end = min(cutStart, p.span.start); regions[regions.count - 1] = r
                        regions.append(TimeSpan(max(cutEnd, r.end), p.span.end))
                    }
                }
            } else {
                regions.append(TimeSpan(hardJoins.contains(p.span.start) ? p.span.start : max(0, p.span.start - pacing.lead), p.span.end))
            }
            lastKeptIdx = i
        }
        if var last = regions.last, let li = lastKeptIdx {
            if !hardJoins.contains(pieces[li].span.end) { last.end = min(asset.duration, last.end + pacing.tail) }
            regions[regions.count - 1] = last
        }

        // 4. The editor's choices win: restored ranges come back, their own removals stay out.
        for k in forceKeep { regions = union(regions, k) }
        for m in manual where !m.restored { regions = subtract(regions, m.span) }

        // 5. Land every edit on a frame boundary, never shrinking kept sound.
        regions = regions.map { TimeSpan(floor($0.start / fd + 1e-6) * fd, min(asset.duration, ceil($0.end / fd - 1e-6) * fd)) }
            .filter { $0.duration >= fd }
        var fixed: [TimeSpan] = []
        for r in regions {
            if var last = fixed.last, r.start <= last.end { last.end = max(last.end, r.end); fixed[fixed.count - 1] = last }
            else { fixed.append(r) }
        }

        var clips = fixed.map { Clip(assetId: asset.id, srcIn: $0.start, srcOut: $0.end) }
        // The editor's splits: break clips at those source times (frame-snapped).
        for sp in splitPoints.sorted() {
            let t = (sp / fd).rounded() * fd
            if let i = clips.firstIndex(where: { t > $0.srcIn + fd / 2 && t < $0.srcOut - fd / 2 }) {
                let c = clips[i]
                clips[i] = Clip(assetId: c.assetId, srcIn: c.srcIn, srcOut: t)
                clips.insert(Clip(assetId: c.assetId, srcIn: t, srcOut: c.srcOut), at: i + 1)
            }
        }
        let removed = describeRemovals(asset: asset, kept: fixed, pieces: pieces, findings: findings, manual: manual, words: words)
        return Plan(clips: clips, removed: removed, hardJoins: hardJoins)
    }

    /// The lowest-energy envelope frame within `radius` of `t`.
    static func quietestPoint(_ a: MediaAnalysis, around t: Double, radius: Double) -> Double {
        let lo = max(0, Int((t - radius) / a.hop)), hi = min(a.envelope.count - 1, Int((t + radius) / a.hop))
        guard lo <= hi else { return t }
        var best = lo
        for i in lo...hi where a.envelope[i] < a.envelope[best] { best = i }
        return Double(best) * a.hop + a.hop / 2
    }

    static func union(_ regions: [TimeSpan], _ add: TimeSpan) -> [TimeSpan] {
        var all = (regions + [add]).sorted { $0.start < $1.start }
        var out: [TimeSpan] = []
        for r in all {
            if var last = out.last, r.start <= last.end { last.end = max(last.end, r.end); out[out.count - 1] = last }
            else { out.append(r) }
        }
        all = out
        return all
    }

    static func subtract(_ regions: [TimeSpan], _ cut: TimeSpan) -> [TimeSpan] {
        regions.flatMap { r -> [TimeSpan] in
            guard r.overlaps(cut) else { return [r] }
            var out: [TimeSpan] = []
            if cut.start > r.start { out.append(TimeSpan(r.start, cut.start)) }
            if cut.end < r.end { out.append(TimeSpan(cut.end, r.end)) }
            return out
        }
    }

    static func describeRemovals(asset: MediaAsset, kept: [TimeSpan], pieces: [Piece], findings: [FlubDetector.Finding],
                                 manual: [RemovedRange], words: [Word]) -> [RemovedRange] {
        var gaps: [TimeSpan] = []
        var t = 0.0
        for k in kept { if k.start - t > 1e-4 { gaps.append(TimeSpan(t, k.start)) }; t = k.end }
        if asset.duration - t > 1e-4 { gaps.append(TimeSpan(t, asset.duration)) }

        var out: [RemovedRange] = []
        for (gi, gap) in gaps.enumerated() {
            // Split a gap that holds several flubs so each reads as its own decision.
            let flubPieces = pieces.filter { !$0.keep && $0.finding != nil && $0.span.overlaps(gap) }
            var parts: [(TimeSpan, Int?)] = []
            if flubPieces.isEmpty {
                parts = [(gap, nil)]
            } else {
                var cur = gap.start
                var curF = flubPieces[0].finding
                for (a, b) in zip(flubPieces, flubPieces.dropFirst()) where b.finding != a.finding {
                    let boundary = (a.span.end + b.span.start) / 2
                    parts.append((TimeSpan(cur, boundary), curF)); cur = boundary; curF = b.finding
                }
                parts.append((TimeSpan(cur, gap.end), curF))
            }
            for (pi, (g, f)) in parts.enumerated() {
                let text = words.filter { g.contains(($0.start + $0.end) / 2) }.map(\.text).joined(separator: " ")
                let reason: CutReason
                var note: String
                if let m = manual.first(where: { !$0.restored && $0.span.overlaps(g) }) {
                    reason = .manual; note = m.note
                } else if let f {
                    reason = findings[f].reason; note = findings[f].note
                } else if (gi == 0 && g.start < 0.001) || (gi == gaps.count - 1 && g.end > asset.duration - 0.001) {
                    reason = .lead; note = String(format: "%.1fs before the first word / after the last", g.duration)
                } else {
                    reason = .silence; note = String(format: "Pause shortened by %.2fs", g.duration)
                }
                if !text.isEmpty && reason != .silence { note += note.isEmpty ? "“\(text)”" : " — “\(text)”" }
                out.append(RemovedRange(id: "r\(gi)_\(pi)_\(Int(g.start * 1000))", assetId: asset.id, span: g, reason: reason, note: note))
            }
        }
        return out
    }
}
