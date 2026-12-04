import Foundation

/// Many clips, one story. Splits every clip's speech into lines, finds the same line said in different
/// takes, picks one take per line, and assembles the edit line by line in story order — so mixing takes
/// never plays the scene out of order.
public enum TakeMatcher {
    /// A line: a run of one clip's words, ended by . ? ! or a pause of 0.6 s or more.
    public struct Line: Equatable {
        public var assetId: String
        public var from: Int
        public var to: Int
        public var norm: [String]     // the words still in play (own flubs left out), for matching
    }

    static func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// Every word of the clip belongs to exactly one line.
    public static func lines(assetId: String, _ a: MediaAnalysis, findings: [FlubDetector.Finding]) -> [Line] {
        let w = a.words
        guard !w.isEmpty else { return [] }
        var flubbed = Set<Int>()
        for f in findings where f.reason != .otherTake { for i in f.from...f.to where i < w.count { flubbed.insert(i) } }
        var out: [Line] = []
        var start = 0
        for i in w.indices {
            let t = w[i].text.trimmingCharacters(in: .whitespaces)
            let endsSentence = t.hasSuffix(".") || t.hasSuffix("?") || t.hasSuffix("!")
            let pause = i + 1 < w.count && w[i + 1].start - w[i].end >= 0.6
            if i == w.count - 1 || endsSentence || pause {
                let n = (start...i).filter { !flubbed.contains($0) }.map { norm(w[$0].text) }.filter { !$0.isEmpty }
                out.append(Line(assetId: assetId, from: start, to: i, norm: n))
                start = i + 1
            }
        }
        return out
    }

    static func lcs(_ x: [String], _ y: [String]) -> Int {
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var prev = [Int](repeating: 0, count: y.count + 1)
        for a in x {
            var cur = [Int](repeating: 0, count: y.count + 1)
            for (j, b) in y.enumerated() { cur[j + 1] = a == b ? prev[j] + 1 : max(prev[j + 1], cur[j]) }
            prev = cur
        }
        return prev[y.count]
    }

    /// Same line? Most of the shorter delivery appears, in order, in the longer one.
    static func sameLine(_ a: Line, _ b: Line) -> Bool {
        let s = min(a.norm.count, b.norm.count), l = max(a.norm.count, b.norm.count)
        guard s >= 4 else { return false }
        let m = lcs(a.norm, b.norm)
        return Double(m) >= 0.75 * Double(s) && Double(m) >= 0.4 * Double(l)
    }

    // MARK: - Matching

    public struct Result {
        public var groups: [TakeGroup]
        /// Story order: each slot is a take group id or a single line said once.
        public var slots: [Slot]
    }

    public enum Slot: Equatable {
        case group(String)
        case line(Line)
        case whole(String)      // a clip with no speech: used as it is
    }

    /// Finds the takes and the story order. Choices the editor pinned in `previous` are kept.
    public static func match(_ p: Project, _ analyses: [String: MediaAnalysis], previous: [TakeGroup] = []) -> Result {
        let assets = p.storyOrder.filter { analyses[$0.id] != nil }
        var linesByAsset: [String: [Line]] = [:]
        for m in assets { linesByAsset[m.id] = lines(assetId: m.id, analyses[m.id]!, findings: p.findings[m.id] ?? []) }

        // Pair up lines between every two clips: in order, one-to-one (an alignment, like a diff), so
        // similar-but-different lines of a script can't all collapse into one.
        var all: [Line] = []
        var range: [String: Range<Int>] = [:]
        for m in assets { let ls = linesByAsset[m.id] ?? []; range[m.id] = all.count..<(all.count + ls.count); all += ls }
        var pairs: [(i: Int, j: Int, score: Double)] = []
        for (x, mx) in assets.enumerated() {
            for my in assets[(x + 1)...] {
                pairs += align(Array(range[mx.id]!), Array(range[my.id]!), all)
            }
        }
        // Join the best pairs first; never put two lines of the same clip in one group.
        var parent = Array(all.indices)
        var clipsIn: [Int: Set<String>] = Dictionary(uniqueKeysWithValues: all.indices.map { ($0, [all[$0].assetId]) })
        func find(_ i: Int) -> Int { var i = i; while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }; return i }
        for pr in pairs.sorted(by: { $0.score > $1.score }) {
            let ri = find(pr.i), rj = find(pr.j)
            guard ri != rj, clipsIn[ri]!.isDisjoint(with: clipsIn[rj]!) else { continue }
            parent[rj] = ri
            clipsIn[ri]!.formUnion(clipsIn[rj]!)
        }
        var members: [Int: [Int]] = [:]
        for i in all.indices { members[find(i), default: []].append(i) }
        var groupOfLine: [Int: String] = [:]
        var rawGroups: [String: [Int]] = [:]
        for (root, ms) in members where Set(ms.map { all[$0].assetId }).count >= 2 {
            let gid = "g\(root)"
            rawGroups[gid] = ms
            for m in ms { groupOfLine[m] = gid }
        }

        // Story order: the first clip sets it; later clips slot their own lines after the last shared one.
        var slots: [Slot] = []
        var offset = 0
        for m in assets {
            let ls = linesByAsset[m.id] ?? []
            if ls.isEmpty { slots.append(.whole(m.id)); offset += 0; continue }
            let idx = Array(offset..<(offset + ls.count))
            offset += ls.count
            func pos(_ gid: String) -> Int? { slots.firstIndex(of: .group(gid)) }
            var cursor = idx.lazy.compactMap { groupOfLine[$0].flatMap(pos) }.first ?? slots.count
            for li in idx {
                if let gid = groupOfLine[li] {
                    if let at = pos(gid) { cursor = at + 1 } else { slots.insert(.group(gid), at: cursor); cursor += 1 }
                } else {
                    slots.insert(.line(all[li]), at: cursor); cursor += 1
                }
            }
        }

        // Pick a take per group, in story order. Complete beats partial; later takes and staying in the
        // same take as the line before break ties (every switch between takes is a visible jump).
        let rank = Dictionary(uniqueKeysWithValues: assets.enumerated().map { ($1.id, $0) })
        var groups: [TakeGroup] = []
        var prevAsset: String?
        for slot in slots {
            switch slot {
            case .line(let l): if !l.norm.isEmpty { prevAsset = l.assetId }
            case .whole(let id): prevAsset = id
            case .group(let gid):
                let takes = rawGroups[gid]!.map { all[$0] }.sorted { (rank[$0.assetId] ?? 0, $0.from) < (rank[$1.assetId] ?? 0, $1.from) }
                let refs = takes.map { TakeRef(assetId: $0.assetId, from: $0.from, to: $0.to) }
                let longest = Double(takes.map(\.norm.count).max() ?? 1)
                func score(_ i: Int) -> Double {
                    let t = takes[i]
                    let complete = Double(t.norm.count) / longest
                    let later = Double(rank[t.assetId] ?? 0) / Double(max(1, assets.count - 1))
                    let stay = t.assetId == prevAsset ? 1.0 : 0
                    return 3 * complete + 0.5 * later + 0.8 * stay
                }
                var chosen = takes.indices.max { score($0) < score($1) } ?? 0
                var reason = describe(takes, chosen, prevAsset: prevAsset, rank: rank)
                var pinned = false
                // Keep an editor's pick when the same take is still in the group.
                if let old = previous.first(where: { $0.pinned && $0.takes.contains(where: { o in refs.contains { overlaps($0, o) } }) }),
                   let keep = refs.firstIndex(where: { overlaps($0, old.takes[old.chosen]) }) {
                    chosen = keep; reason = "Your pick"; pinned = true
                }
                let w = analyses[takes[chosen].assetId]!.words
                var g = TakeGroup(id: gid, text: w[takes[chosen].from...takes[chosen].to].map(\.text).joined(separator: " "),
                                  takes: refs, chosen: chosen, reason: reason)
                g.pinned = pinned
                groups.append(g)
                prevAsset = takes[chosen].assetId
            }
        }
        return Result(groups: groups, slots: slots)
    }

    /// Best in-order, one-to-one pairing of two clips' lines (dynamic programming over the line lists).
    static func align(_ xs: [Int], _ ys: [Int], _ all: [Line]) -> [(i: Int, j: Int, score: Double)] {
        let n = xs.count, m = ys.count
        guard n > 0, m > 0 else { return [] }
        var sim = [[Double]](repeating: [Double](repeating: 0, count: m), count: n)
        for a in 0..<n where all[xs[a]].norm.count >= 4 {
            for b in 0..<m where sameLine(all[xs[a]], all[ys[b]]) {
                let l = Double(lcs(all[xs[a]].norm, all[ys[b]].norm))
                sim[a][b] = l / Double(max(all[xs[a]].norm.count, all[ys[b]].norm.count)) + 0.01 * l
            }
        }
        var dp = [[Double]](repeating: [Double](repeating: 0, count: m + 1), count: n + 1)
        for a in 1...n { for b in 1...m {
            dp[a][b] = max(dp[a - 1][b], dp[a][b - 1], sim[a - 1][b - 1] > 0 ? dp[a - 1][b - 1] + sim[a - 1][b - 1] : 0)
        } }
        var out: [(Int, Int, Double)] = []
        var a = n, b = m
        while a > 0 && b > 0 {
            if sim[a - 1][b - 1] > 0 && abs(dp[a][b] - (dp[a - 1][b - 1] + sim[a - 1][b - 1])) < 1e-9 {
                out.append((xs[a - 1], ys[b - 1], sim[a - 1][b - 1])); a -= 1; b -= 1
            } else if dp[a - 1][b] >= dp[a][b - 1] { a -= 1 } else { b -= 1 }
        }
        return out
    }

    static func overlaps(_ a: TakeRef, _ b: TakeRef) -> Bool { a.assetId == b.assetId && a.from <= b.to && b.from <= a.to }

    static func describe(_ takes: [Line], _ c: Int, prevAsset: String?, rank: [String: Int]) -> String {
        let n = takes[c].norm.count
        let fullest = takes.map(\.norm.count).max() ?? n
        if takes.filter({ $0.norm.count == fullest }).count == 1 && n == fullest && takes.count > 1 { return "The most complete take" }
        if takes[c].assetId == prevAsset { return "Complete, and stays in the same take as the line before" }
        if rank[takes[c].assetId] == takes.compactMap({ rank[$0.assetId] }).max() { return "The latest complete take" }
        return "A complete take"
    }

    /// The takes not used, as removals for each clip (shown as "Other take used").
    public static func alternateFindings(_ p: Project) -> [String: [FlubDetector.Finding]] {
        var out: [String: [FlubDetector.Finding]] = [:]
        let names = Dictionary(uniqueKeysWithValues: p.media.map { ($0.id, $0.fileName) })
        for g in p.takeGroups {
            let used = g.takes[g.chosen]
            for (i, t) in g.takes.enumerated() where i != g.chosen {
                out[t.assetId, default: []].append(FlubDetector.Finding(
                    from: t.from, to: t.to, reason: .otherTake,
                    note: "Using take \(g.chosen + 1) of \(g.takes.count) (\(names[used.assetId] ?? "another clip"))"))
                _ = i
            }
        }
        return out
    }

    // MARK: - Assembly

    /// Builds the timeline: each slot in story order contributes the kept parts of its chosen take.
    /// `planned` is each clip's own cut (source order). Line boundaries sit in the pauses between lines.
    public static func assemble(_ p: Project, _ analyses: [String: MediaAnalysis], planned: [String: [Clip]], slots: [Slot]) -> [Clip] {
        // Region of each line in its clip: from the pause before it to the pause after it.
        var regions: [String: [(from: Int, to: Int, span: TimeSpan)]] = [:]
        for m in p.media {
            guard let a = analyses[m.id] else { continue }
            let ls = lines(assetId: m.id, a, findings: [])
            // Boundary after each line; never earlier than the one before, so regions tile the clip without overlap.
            var b: [Double] = [0]
            for k in 0..<max(0, ls.count - 1) { b.append(max(b.last!, boundary(a, after: ls[k].to, frame: m.frameDuration))) }
            b.append(max(b.last!, m.duration))
            var r: [(Int, Int, TimeSpan)] = []
            for (k, l) in ls.enumerated() { r.append((l.from, l.to, TimeSpan(b[k], b[k + 1]))) }
            regions[m.id] = r
        }
        let groups = Dictionary(uniqueKeysWithValues: p.takeGroups.map { ($0.id, $0) })

        func pieces(_ assetId: String, _ span: TimeSpan) -> [(clip: Clip, parent: String)] {
            let fd = p.asset(assetId)?.frameDuration ?? 1.0 / 30
            return (planned[assetId] ?? []).compactMap { c in
                let s = max(c.srcIn, span.start), e = min(c.srcOut, span.end)
                guard e - s >= fd * 0.5 else { return nil }
                return (Clip(assetId: assetId, srcIn: s, srcOut: e), c.id)
            }
        }
        func lineSpan(_ assetId: String, from: Int, to: Int) -> TimeSpan? {
            guard let rs = regions[assetId] else { return nil }
            let inside = rs.filter { $0.from <= to && from <= $0.to }
            guard let f = inside.first, let l = inside.last else { return nil }
            return TimeSpan(f.span.start, l.span.end)
        }

        var out: [(clip: Clip, parent: String)] = []
        var used = Set<String>()
        for slot in slots {
            switch slot {
            case .whole(let id):
                out += pieces(id, TimeSpan(0, p.asset(id)?.duration ?? 0))
            case .line(let l):
                if let s = lineSpan(l.assetId, from: l.from, to: l.to) { out += pieces(l.assetId, s) }
            case .group(let gid):
                guard let g = groups[gid] else { continue }
                used.insert(gid)
                let t = g.takes[g.chosen]
                if let s = lineSpan(t.assetId, from: t.from, to: t.to) { out += pieces(t.assetId, s) }
            }
        }
        // Join pieces that came from the same planned clip and still follow on (no new edit point there).
        var merged: [(clip: Clip, parent: String)] = []
        for x in out {
            if var last = merged.last, last.parent == x.parent, abs(last.clip.srcOut - x.clip.srcIn) < 1e-6 {
                last.clip.srcOut = x.clip.srcOut
                merged[merged.count - 1] = last
            } else { merged.append(x) }
        }
        // Keep the planned clip's id on its first piece, so selection survives re-planning.
        var seen = Set<String>()
        // A sliver under half a second from another clip, not next to the rest of its own clip, is a
        // mis-timed word edge rather than a line (Whisper sometimes starts a take on a stray word).
        merged = merged.enumerated().filter { k, x in
            guard x.clip.srcOut - x.clip.srcIn < 0.5, merged.count > 1 else { return true }
            func joins(_ y: Clip?) -> Bool {
                guard let y, y.assetId == x.clip.assetId else { return false }
                return min(abs(y.srcIn - x.clip.srcOut), abs(x.clip.srcIn - y.srcOut)) < 1.0
            }
            return joins(k > 0 ? merged[k - 1].clip : nil) || joins(k + 1 < merged.count ? merged[k + 1].clip : nil)
        }.map(\.element)
        return merged.map { x in
            var c = x.clip
            if !seen.contains(x.parent) { c.id = x.parent; seen.insert(x.parent) }
            return c
        }
    }

    /// The cut point between two lines: inside the pause between them, on a frame.
    static func boundary(_ a: MediaAnalysis, after k: Int, frame: Double) -> Double {
        let w = a.words
        guard k + 1 < w.count else { return w[k].end }
        let b = (w[k].end + w[k + 1].start) / 2
        var best: TimeSpan?
        var bestD = Double.infinity
        for n in 1..<max(1, a.speech.count) where a.speech[n].start > a.speech[n - 1].end {
            let g = TimeSpan(a.speech[n - 1].end, a.speech[n].start)
            let d = b < g.start ? g.start - b : b > g.end ? b - g.end : 0
            if d < bestD { bestD = d; best = g }
        }
        let t = (best != nil && bestD <= 0.45) ? (best!.start + best!.end) / 2
            : ProjectEditor.quietest(a, from: max((w[k].start + w[k].end) / 2, w[k].end - 0.15),
                                     to: min((w[k + 1].start + w[k + 1].end) / 2, w[k + 1].start + 0.12))
        return (t / frame).rounded() * frame
    }
}
