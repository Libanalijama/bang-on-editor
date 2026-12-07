import Accelerate
import Foundation

/// Several cameras filming the same moment. One angle's sound (and transcript) carries the edit; the
/// picture can come from any angle. Every edit decision stays on the sound angle's source time, and the
/// choice of angle is a layer on top: automatic cuts to whoever is speaking, plus the editor's overrides.
public enum Multicam {

    // MARK: - Sync

    public struct Sync: Equatable {
        /// angle time = master time − offset (the angle started `offset` seconds after the master).
        public var offset: Double
        /// Correlation of the two soundtracks at that offset (0…1).
        public var score: Double
        /// How far the best match stands above the next best one elsewhere (≥ 1).
        public var peakRatio: Double
        /// Seconds the two recordings overlap.
        public var overlap: Double
        public var confident: Bool { score >= 0.35 && peakRatio >= 1.4 && overlap >= 20 }
    }

    /// Finds the offset between two recordings of the same moment from their loudness envelopes.
    public static func sync(master a: MediaAnalysis, angle b: MediaAnalysis) -> Sync? {
        let x = feature(a), y = feature(b)
        guard x.count > 200, y.count > 200 else { return nil }
        let r = xcorr(x, y)                       // r[k + y.count - 1] = Σ x[i + k]·y[i]
        let minOverlap = Int(20 / a.hop)
        var best = -Float.infinity, bestK = 0
        for idx in r.indices {
            let k = idx - (y.count - 1)
            let ov = min(x.count, y.count + k) - max(0, k)
            guard ov >= minOverlap else { continue }
            if r[idx] > best { best = r[idx]; bestK = k }
        }
        guard best > -Float.infinity else { return nil }
        // Next best peak at least 2 s away, for how distinct the match is.
        let away = Int(2 / a.hop)
        var second: Float = 0
        for idx in r.indices where abs((idx - (y.count - 1)) - bestK) > away {
            let k = idx - (y.count - 1)
            let ov = min(x.count, y.count + k) - max(0, k)
            if ov >= minOverlap { second = max(second, r[idx]) }
        }
        let score = pearson(x, y, lag: bestK)
        let ov = Double(min(x.count, y.count + bestK) - max(0, bestK)) * a.hop
        return Sync(offset: Double(bestK) * a.hop, score: score, peakRatio: second > 0 ? Double(best / second) : 99, overlap: ov)
    }

    /// Fine-tunes an offset to the sample on the raw audio (16 kHz), searching ±60 ms around it in the
    /// loudest 10 s the two share.
    public static func refine(_ s: Sync, master: [Float], angle: [Float], envelope: [Float], hop: Double) -> Sync {
        let sr = Double(AudioAnalysis.sampleRate)
        let lag0 = Int((s.offset * sr).rounded())
        let win = Int(10 * sr), search = Int(0.06 * sr)
        // Loudest 10 s window inside the overlap (on the master's envelope).
        let lo = max(0, lag0) + search, hi = min(master.count, angle.count + lag0) - search - win
        guard hi > lo else { return s }
        let step = Int(1 / hop)
        var bestStart = lo, bestE: Float = -.infinity
        var t = lo
        while t <= hi {
            let e0 = Int(Double(t) / sr / hop), e1 = min(envelope.count, e0 + Int(10 / hop))
            if e1 > e0 { let m = envelope[e0..<e1].reduce(0, +) / Float(e1 - e0); if m > bestE { bestE = m; bestStart = t } }
            t += step * Int(sr * hop)
        }
        var bestLag = lag0, bestDot = -Float.infinity
        master.withUnsafeBufferPointer { mp in
            angle.withUnsafeBufferPointer { ap in
                for lag in (lag0 - search)...(lag0 + search) {
                    let ai = bestStart - lag
                    guard ai >= 0, ai + win <= ap.count else { continue }
                    var d: Float = 0
                    vDSP_dotpr(mp.baseAddress! + bestStart, 1, ap.baseAddress! + ai, 1, &d, vDSP_Length(win))
                    if d > bestDot { bestDot = d; bestLag = lag }
                }
            }
        }
        var out = s
        out.offset = Double(bestLag) / sr
        return out
    }

    /// Envelope in dB, floored at the noise and normalised to zero mean and unit spread, so two mics at
    /// different gains and distances still line up.
    static func feature(_ a: MediaAnalysis) -> [Float] {
        let floor = a.noiseFloorDb
        var v = a.envelope.map { max($0, floor) }
        var mean: Float = 0, sd: Float = 0
        vDSP_normalize(v, 1, &v, 1, &mean, &sd, vDSP_Length(v.count))
        return v.map { $0.isFinite ? $0 : 0 }
    }

    static func pearson(_ x: [Float], _ y: [Float], lag k: Int) -> Double {
        let i0 = max(0, k), i1 = min(x.count, y.count + k)
        guard i1 - i0 > 10 else { return 0 }
        let xs = Array(x[i0..<i1]), ys = Array(y[(i0 - k)..<(i1 - k)])
        let mx = vDSP.mean(xs), my = vDSP.mean(ys)
        let dx = vDSP.add(-mx, xs), dy = vDSP.add(-my, ys)
        let num = vDSP.dot(dx, dy), den = sqrt(vDSP.sumOfSquares(dx) * vDSP.sumOfSquares(dy))
        return den > 0 ? Double(num / den) : 0
    }

    /// Full cross-correlation by FFT. Index k + y.count − 1 holds Σ x[i + k]·y[i].
    static func xcorr(_ x: [Float], _ y: [Float]) -> [Float] {
        let need = x.count + y.count - 1
        var log2n = 1
        while (1 << log2n) < need { log2n += 1 }
        let n = 1 << log2n, half = n / 2
        guard let setup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }
        func forward(_ s: [Float]) -> ([Float], [Float]) {
            var buf = s + [Float](repeating: 0, count: n - s.count)
            var re = [Float](repeating: 0, count: half), im = [Float](repeating: 0, count: half)
            re.withUnsafeMutableBufferPointer { rp in im.withUnsafeMutableBufferPointer { ip in
                var sc = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                buf.withUnsafeMutableBytes { b in
                    vDSP_ctoz(b.bindMemory(to: DSPComplex.self).baseAddress!, 2, &sc, 1, vDSP_Length(half))
                }
                vDSP_fft_zrip(setup, &sc, 1, vDSP_Length(log2n), FFTDirection(FFT_FORWARD))
            } }
            return (re, im)
        }
        let (xr, xi) = forward(x), (yr, yi) = forward(y)
        // X · conj(Y); bin 0 packs DC (real) and Nyquist (imag) separately.
        var pr = [Float](repeating: 0, count: half), pi = [Float](repeating: 0, count: half)
        pr[0] = xr[0] * yr[0]; pi[0] = xi[0] * yi[0]
        for k in 1..<half {
            pr[k] = xr[k] * yr[k] + xi[k] * yi[k]
            pi[k] = xi[k] * yr[k] - xr[k] * yi[k]
        }
        var out = [Float](repeating: 0, count: n)
        pr.withUnsafeMutableBufferPointer { rp in pi.withUnsafeMutableBufferPointer { ip in
            var sc = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
            vDSP_fft_zrip(setup, &sc, 1, vDSP_Length(log2n), FFTDirection(FFT_INVERSE))
            out.withUnsafeMutableBytes { b in
                vDSP_ztoc(&sc, 1, b.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(half))
            }
        } }
        // Lags −(y.count−1)…−1 sit at the end of the circular result; 0…x.count−1 at the start.
        return Array(out[(n - (y.count - 1))..<n]) + Array(out[0..<x.count])
    }

    // MARK: - Groups

    /// Finds clips that recorded the same moment and groups them. The angle with the clearest sound
    /// (speech level over noise floor) carries the audio and the transcript.
    public static func findGroups(_ media: [MediaAsset], _ an: [String: MediaAnalysis],
                                  wav: (MediaAsset) -> [Float]? = { _ in nil }) -> [MulticamGroup] {
        let ms = media.filter { $0.hasAudio && an[$0.id] != nil }
        guard ms.count > 1 else { return [] }
        var edges: [String: [(String, Sync)]] = [:]     // a → (b, sync where b time = a time − offset)
        for i in ms.indices {
            for j in (i + 1)..<ms.count {
                let (a, b) = (ms[i], ms[j])
                guard a.isAudioOnly || b.isAudioOnly || abs(a.fps - b.fps) < 0.01, let s = sync(master: an[a.id]!, angle: an[b.id]!), s.confident else { continue }
                edges[a.id, default: []].append((b.id, s))
                var back = s; back.offset = -s.offset
                edges[b.id, default: []].append((a.id, back))
            }
        }
        var seen = Set<String>(), groups: [MulticamGroup] = []
        for m in ms where !seen.contains(m.id) && edges[m.id] != nil {
            var comp: [String] = [], stack = [m.id]
            while let c = stack.popLast() { guard seen.insert(c).inserted else { continue }; comp.append(c); stack += (edges[c] ?? []).map(\.0) }
            guard comp.count > 1 else { continue }
            // A separate recorder was rolling for the sound, so it carries it (the best-sounding one if several).
            let recorders = comp.filter { id in media.first { $0.id == id }?.isAudioOnly == true }
            let master = (recorders.isEmpty ? comp : recorders).max { x, y in
                let ax = an[x]!, ay = an[y]!
                let qx = ax.speechLevelDb - ax.noiseFloorDb, qy = ay.speechLevelDb - ay.noiseFloorDb
                return abs(qx - qy) > 1 ? qx < qy : (media.first { $0.id == x }?.duration ?? 0) < (media.first { $0.id == y }?.duration ?? 0)
            }!
            // Offsets from the master along the strongest links.
            var off: [String: Sync] = [master: Sync(offset: 0, score: 1, peakRatio: 99, overlap: 0)]
            var queue = [master]
            while !queue.isEmpty {
                let c = queue.removeFirst()
                for (d, s) in (edges[c] ?? []).sorted(by: { $0.1.score > $1.1.score }) where off[d] == nil {
                    var t = s; t.offset = off[c]!.offset + s.offset
                    if c == master, let mw = media.first(where: { $0.id == master }).flatMap(wav),
                       let dw = media.first(where: { $0.id == d }).flatMap(wav) {
                        t = refine(t, master: mw, angle: dw, envelope: an[master]!.envelope, hop: an[master]!.hop)
                    }
                    off[d] = t; queue.append(d)
                }
            }
            let order = media.map(\.id).filter { comp.contains($0) }
            let angles = order.map { Angle(assetId: $0, offset: off[$0]?.offset ?? 0, score: off[$0]?.score ?? 0) }
            groups.append(MulticamGroup(id: "mc-\(master)", audio: master, angles: angles))
        }
        return groups
    }

    // MARK: - Choosing angles

    /// Automatic angle per line of the conversation: the angle where a mouth is moving most during the
    /// line (each angle measured against its own usual level), holding the current angle when it's close
    /// or the line is short, so the cut doesn't flicker.
    public static func autoCut(_ g: MulticamGroup, master: MediaAnalysis, faces: [String: FaceActivity.Track],
                               assets: [MediaAsset], sound: [String: MediaAnalysis] = [:]) -> [AngleCut] {
        let lines = TakeMatcher.lines(assetId: g.audio, master, findings: [])
        guard !lines.isEmpty, g.angles.count > 1 else { return [] }
        let w = master.words
        func covers(_ a: Angle, _ s: TimeSpan) -> Bool {
            guard let d = assets.first(where: { $0.id == a.assetId })?.duration else { return false }
            return s.start - a.offset >= 0 && s.end - a.offset <= d
        }
        // Raw scores per line per angle.
        var raw: [[Double?]] = []
        for l in lines {
            let span = TimeSpan(w[l.from].start, w[l.to].end)
            raw.append(g.angles.map { a in
                guard covers(a, span), let f = faces[a.assetId] else { return nil }
                return f.activity(TimeSpan(span.start - a.offset, span.end - a.offset))
            })
        }
        // Mouth opening is measured as a share of each face's height, so angles compare directly. (Dividing
        // by each angle's usual level was tried: it punishes the angle with the main speaker.)
        let norm = [Double](repeating: 1, count: g.angles.count)
        if ProcessInfo.processInfo.environment["MC_DEBUG"] != nil {
            for (k, l) in lines.enumerated() {
                let r = raw[k].map { $0.map { String(format: "%.4f", $0) } ?? "-" }.joined(separator: " ")
                print(String(format: "DBG %6.2f–%6.2f  ", w[l.from].start, w[l.to].end) + r + "  " + w[l.from...l.to].map(\.text).joined(separator: " ").prefix(50))
            }
            print("DBG norm", norm)
        }
        // Best sequence of angles over the whole conversation (Viterbi): each line votes for the angle
        // whose mouth moves most, weighted by its length and by how clearly it wins; every switch costs
        // the same as ~2 s of a clear win, so a lone "yeah" doesn't cut but a run of short lines does.
        let n = g.angles.count, eps = 0.004, switchCost = 0.6
        var reward = [[Double]](repeating: [Double](repeating: 0, count: n), count: lines.count)
        for k in lines.indices {
            let d = w[lines[k].to].end - w[lines[k].from].start
            let present = raw[k].compactMap { $0 }
            let mean = present.isEmpty ? 0 : present.reduce(0, +) / Double(present.count)
            for i in 0..<n {
                guard let v = raw[k][i] else { reward[k][i] = -1e6; continue }   // angle not rolling
                reward[k][i] = present.count < 2 ? 0 : d * log((v / norm[i] + eps) / (mean + eps))
            }
        }
        // Second cue, when the cameras have their own mics: the camera that hears a line louder than it
        // usually does (against the sound camera) is nearer whoever is speaking. Skipped when the soundtracks
        // are copies of each other (exported from an edit).
        let ownMics = g.angles.filter { $0.assetId != g.audio && $0.score < 0.97 && sound[$0.assetId] != nil }
        if !ownMics.isEmpty {
            func meanDb(_ a: MediaAnalysis, _ s: TimeSpan) -> Double? {
                let i0 = max(0, Int(s.start / a.hop)), i1 = min(a.envelope.count, Int(s.end / a.hop))
                guard i1 - i0 > 5 else { return nil }
                return Double(a.envelope[i0..<i1].reduce(0, +)) / Double(i1 - i0)
            }
            var rel = [[Double?]](repeating: [Double?](repeating: nil, count: n), count: lines.count)
            for k in lines.indices {
                let span = TimeSpan(w[lines[k].from].start, w[lines[k].to].end)
                guard let m = meanDb(master, span) else { continue }
                for (i, a) in g.angles.enumerated() {
                    if a.assetId == g.audio { rel[k][i] = 0; continue }
                    guard ownMics.contains(where: { $0.assetId == a.assetId }), let s = sound[a.assetId],
                          let v = meanDb(s, TimeSpan(span.start - a.offset, span.end - a.offset)) else { continue }
                    rel[k][i] = v - m
                }
            }
            for i in 0..<n {
                let v = rel.compactMap { $0[i] }.sorted()
                guard !v.isEmpty else { continue }
                let med = v[v.count / 2]
                for k in lines.indices { rel[k][i] = rel[k][i].map { $0 - med } }
            }
            for k in lines.indices {
                let present = rel[k].compactMap { $0 }
                guard present.count >= 2 else { continue }
                let mean = present.reduce(0, +) / Double(present.count)
                let d = w[lines[k].to].end - w[lines[k].from].start
                for i in 0..<n { if let r = rel[k][i], reward[k][i] > -1e5 { reward[k][i] += d * 0.1 * (r - mean) } }   // 3 dB ≈ a clear lip win
            }
        }
        var score = reward[0], back: [[Int]] = []
        for k in 1..<max(1, lines.count) {
            var next = [Double](repeating: 0, count: n), from = [Int](repeating: 0, count: n)
            for i in 0..<n {
                var best = -Double.infinity
                for j in 0..<n { let v = score[j] - (i == j ? 0 : switchCost); if v > best { best = v; from[i] = j } }
                next[i] = best + reward[k][i]
            }
            score = next; back.append(from)
        }
        var path = [Int](repeating: 0, count: lines.count)
        path[lines.count - 1] = score.indices.max { score[$0] < score[$1] } ?? 0
        if lines.count > 1 { for k in stride(from: lines.count - 1, to: 0, by: -1) { path[k - 1] = back[k - 1][path[k]] } }
        // Cutaways: one camera for more than ~14 s gets a short look at the others (the widest shot, else the
        // next camera) on a short line near the middle of each stretch, so a long answer isn't one static shot.
        let wide = g.angles.indices.max { (g.people[g.angles[$0].assetId] ?? 0) < (g.people[g.angles[$1].assetId] ?? 0) } ?? 0
        var k0 = 0
        while k0 < lines.count {
            var k1 = k0
            while k1 + 1 < lines.count && path[k1 + 1] == path[k0] { k1 += 1 }
            let start = w[lines[k0].from].start, end = w[lines[k1].to].end
            let other = wide != path[k0] ? wide : (path[k0] + 1) % n
            if end - start > 14, k1 - k0 >= 2 {
                let chunks = Int((end - start) / 14)
                for c in 1...chunks {
                    let target = start + (end - start) * Double(c) / Double(chunks + 1)
                    let pick = ((k0 + 1)..<k1).filter { k in
                        let d = w[lines[k].to].end - w[lines[k].from].start
                        return d >= 1.5 && d <= 4.5 && raw[k][other] != nil
                    }.min { abs(w[lines[$0].from].start - target) < abs(w[lines[$1].from].start - target) }
                    if let p = pick { path[p] = other }
                }
            }
            k0 = k1 + 1
        }
        var cuts: [AngleCut] = [AngleCut(at: 0, angle: g.angles[path[0]].assetId)]
        for k in 1..<max(1, lines.count) where path[k] != path[k - 1] {
            // Switch in the pause before the line.
            let prevEnd = w[lines[k - 1].to].end, start = w[lines[k].from].start
            cuts.append(AngleCut(at: max(prevEnd, start - 0.25), angle: g.angles[path[k]].assetId))
        }
        return cuts
    }

    /// The angle used at each part of a master source range: automatic choice, then the editor's
    /// overrides (later ones win); falls back to the sound angle where another angle wasn't rolling.
    public static func segments(_ g: MulticamGroup, _ span: TimeSpan, assets: [MediaAsset]) -> [(span: TimeSpan, angle: String)] {
        var points = Set([span.start, span.end])
        for c in g.auto where c.at > span.start && c.at < span.end { points.insert(c.at) }
        for o in g.overrides {
            for t in [o.span.start, o.span.end] where t > span.start && t < span.end { points.insert(t) }
        }
        // Where each camera starts and stops rolling, so a stretch only partly filmed by one still uses it.
        for a in g.angles {
            guard let d = assets.first(where: { $0.id == a.assetId })?.duration else { continue }
            for t in [a.offset, a.offset + d] where t > span.start + 0.001 && t < span.end - 0.001 { points.insert(t) }
        }
        let ps = points.sorted()
        var out: [(TimeSpan, String)] = []
        for (s, e) in zip(ps, ps.dropFirst()) where e > s {
            let mid = (s + e) / 2
            var angle = g.auto.last { $0.at <= mid }?.angle ?? g.audio
            if let o = g.overrides.last(where: { $0.span.contains(mid) }) { angle = o.angle }
            func rolling(_ id: String) -> Bool {
                guard let a = g.angle(id), let m = assets.first(where: { $0.id == id }), !m.isAudioOnly else { return false }
                return s - a.offset >= -0.001 && e - a.offset <= m.duration + 0.001
            }
            if !rolling(angle) {
                // The sound angle's own picture, else (a sound recorder) the first camera rolling then.
                angle = rolling(g.audio) ? g.audio : (g.angles.map(\.assetId).first(where: rolling) ?? g.audio)
            }
            if let last = out.last, last.1 == angle { out[out.count - 1].0 = TimeSpan(last.0.start, e) } else { out.append((TimeSpan(s, e), angle)) }
        }
        return out
    }

    /// Splits the edit's clips where the angle changes and points each piece's picture at its angle.
    /// Switches near a cut move onto the cut; shots under `minShot` seconds join the shot before.
    public static func apply(_ clips: [Clip], _ p: Project, minShot: Double = 1.0) -> [Clip] {
        guard !p.multicam.isEmpty else { return clips }
        var out: [Clip] = []
        for c in clips {
            guard let g = p.multicam.first(where: { $0.audio == c.assetId }) else { out.append(c); continue }
            var segs = segments(g, TimeSpan(c.srcIn, c.srcOut), assets: p.media)
            // Snap: a switch within 0.4 s of the clip's edge happens on the edge instead.
            if segs.count > 1, segs[0].span.duration < 0.4 { segs[1].span.start = segs[0].span.start; segs.removeFirst() }
            if segs.count > 1, segs[segs.count - 1].span.duration < 0.4 { segs[segs.count - 2].span.end = segs.last!.span.end; segs.removeLast() }
            // Short shots in the middle join the one before.
            var merged: [(span: TimeSpan, angle: String)] = []
            for s in segs {
                if let last = merged.last, s.span.duration < minShot || last.angle == s.angle {
                    merged[merged.count - 1].span.end = s.span.end
                } else { merged.append(s) }
            }
            for (k, s) in merged.enumerated() {
                var piece = Clip(id: k == 0 ? c.id : "\(c.id)-\(k)", assetId: c.assetId, srcIn: s.span.start, srcOut: s.span.end)
                if s.angle != g.audio, let a = g.angle(s.angle) { piece.video = s.angle; piece.videoIn = s.span.start - a.offset }
                out.append(piece)
            }
        }
        return out
    }
}

extension Multicam {
    /// After the groups are known: measures faces in every angle (cached), records who is in each
    /// angle and builds the automatic cut. Keeps the editor's overrides of a group that was already there.
    public static func prepare(_ p: inout Project, _ an: [String: MediaAnalysis], analyzer: Analyzer,
                               progress: ((String) -> Void)? = nil) {
        for gi in p.multicam.indices {
            let g = p.multicam[gi]
            // All cameras at once (the Mac's video decoder runs several sessions in parallel).
            let ms = g.angles.compactMap { p.asset($0.assetId) }.filter { !$0.isAudioOnly }
            var got = [FaceActivity.Track?](repeating: nil, count: ms.count)
            var pct = [Double](repeating: 0, count: ms.count)
            let lock = NSLock()
            progress?("Looking at faces in \(ms.count) cameras")
            DispatchQueue.concurrentPerform(iterations: ms.count) { k in
                let t = try? analyzer.faces(ms[k], progress: { f in
                    lock.lock(); pct[k] = f; let avg = pct.reduce(0, +) / Double(pct.count); lock.unlock()
                    progress?("Looking at faces in \(ms.count) cameras · \(Int(avg * 100))%")
                })
                lock.lock(); got[k] = t; lock.unlock()
            }
            var faces: [String: FaceActivity.Track] = [:]
            for (k, m) in ms.enumerated() { if let t = got[k] { faces[m.id] = t; p.multicam[gi].people[m.id] = t.people } }
            if let master = an[g.audio] {
                p.multicam[gi].auto = autoCut(p.multicam[gi], master: master, faces: faces, assets: p.media, sound: an)
            }
        }
    }

    /// New groups found by sync, keeping the overrides of groups with the same sound angle.
    public static func merge(_ found: [MulticamGroup], into old: [MulticamGroup]) -> [MulticamGroup] {
        found.map { g in
            var g = g
            if let o = old.first(where: { $0.audio == g.audio }) { g.overrides = o.overrides; g.auto = o.auto; g.people = o.people }
            return g
        }
    }
}
