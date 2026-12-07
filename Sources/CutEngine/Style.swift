import CoreGraphics
import Foundation

// MARK: - A reference video's style, measured

/// "Cut it like this video": what was measured from a reference (cut rhythm, pauses, loudness) and what the
/// AI saw in its frames (captions, graphics, colour, framing, energy).
public struct ReferenceStyle: Codable, Equatable {
    public var path: String
    public var analysedSeconds: Double
    public var cutsPerMinute: Double
    public var medianShot: Double
    public var shortShot: Double          // 25th percentile
    public var longShot: Double           // 75th percentile
    public var wordsPerMinute: Double?
    /// Pauses between phrases, from the measured sound (nil when music under the voice hides them).
    public var medianPause: Double?
    public var longPause: Double?         // 90th percentile
    public var loudness: Double?
    public var summary = ""
    public var captions = ""
    public var graphics = ""
    public var music = ""
    public var sound = ""
    public var color = ""
    public var punchIns = false
    public var punchZoom = 1.15
    /// Frames of the reference (full size) the graphics designer gets to look at.
    public var frames: [String] = []
    /// How its on-screen text moves in (measured at 30 fps), with frame strips for the designer.
    public var entrances: [Motion.Entrance]?
    /// Its moves, in order, each with the kind of line that sets it off and how to rebuild it
    /// ("on a list of three roles: a slanted three-way split, stock of each, a label on each, pop per label").
    public var moves: [String]?
    public var name: String { (path as NSString).lastPathComponent }

    public init(path: String, analysedSeconds: Double, cutsPerMinute: Double, medianShot: Double, shortShot: Double, longShot: Double) {
        self.path = path; self.analysedSeconds = analysedSeconds; self.cutsPerMinute = cutsPerMinute
        self.medianShot = medianShot; self.shortShot = shortShot; self.longShot = longShot
    }

    /// The numbers in a line, for the AI and the status bar.
    public var measured: String {
        var s = String(format: "%.0f cuts/min, shots %.1f s typical (%.1f–%.1f s)", cutsPerMinute, medianShot, shortShot, longShot)
        if let w = wordsPerMinute { s += String(format: ", %.0f words/min", w) }
        if let m = medianPause, let l = longPause { s += String(format: ", pauses %.2f s typical, %.2f s at most", m, l) }
        if let l = loudness { s += String(format: ", %.0f LUFS", l) }
        if punchIns { s += String(format: ", punch-in zooms (~%.0f%%)", (punchZoom - 1) * 100) }
        return s
    }

    /// What the graphics designer and the captions get told about the reference.
    public var designBrief: String {
        var parts = ["Match the style of the reference video \"\(name)\": \(summary)"]
        if !graphics.isEmpty { parts.append("Its graphics: \(graphics)") }
        if !captions.isEmpty { parts.append("Its captions: \(captions)") }
        if !color.isEmpty { parts.append("Its colour and look: \(color)") }
        return parts.joined(separator: "\n")
    }

    /// Pause settings that leave about as much air as the reference does.
    public var feel: Feel? {
        guard let m = medianPause, let l = longPause else { return nil }
        let maxPause = min(0.9, max(0.12, l))
        return Feel(maxPause: maxPause, tail: min(0.22, max(0.05, m * 0.55)), lead: min(0.18, max(0.04, m * 0.45)))
    }
}

public enum StyleAnalyzer {
    public static func percentile(_ xs: [Double], _ q: Double) -> Double? {
        guard !xs.isEmpty else { return nil }
        let s = xs.sorted()
        let i = min(Double(s.count - 1), max(0, q * Double(s.count - 1)))
        let lo = Int(i.rounded(.down)), hi = Int(i.rounded(.up))
        return s[lo] + (s[hi] - s[lo]) * (i - Double(lo))
    }

    /// Cut times with double detections (a flash, a dissolve) merged: cuts closer than 0.1 s are one cut.
    public static func dedupe(_ cuts: [Double]) -> [Double] {
        var out: [Double] = []
        for c in cuts.sorted() where out.last.map({ c - $0 >= 0.1 }) ?? true { out.append(c) }
        return out
    }

    /// Shot lengths from the cut times of a stretch of video.
    public static func shots(cuts: [Double], length: Double) -> [Double] {
        let pts = [0] + dedupe(cuts).filter { $0 > 0.05 && $0 < length - 0.05 } + [length]
        return zip(pts, pts.dropFirst()).map { $1 - $0 }.filter { $0 > 0.04 }
    }

    /// Pauses between phrases, from the measured speech. Nil when speech covers nearly everything
    /// (music or noise under the voice), because then the gaps can't be trusted.
    public static func pauses(speech: [TimeSpan], length: Double) -> (median: Double, long: Double)? {
        let covered = speech.reduce(0) { $0 + $1.duration }
        guard length > 0, covered / length < 0.92, speech.count > 4 else { return nil }
        let gaps = zip(speech, speech.dropFirst()).map { $1.start - $0.end }.filter { $0 > 0.02 && $0 < 2.5 }
        guard gaps.count >= 4, let m = percentile(gaps, 0.5), let l = percentile(gaps, 0.9) else { return nil }
        return (m, l)
    }

    /// Measures a reference video and asks the AI to describe its look. `seconds` caps how much is read.
    public static func analyze(path: String, workDir: String, seconds: Double = 360,
                               progress: @escaping (String) -> Void = { _ in }) throws -> ReferenceStyle {
        let fm = FileManager.default
        try fm.createDirectory(atPath: workDir, withIntermediateDirectories: true)
        let ffmpeg = try Tools.require("ffmpeg"), ffprobe = try Tools.require("ffprobe")
        let dur = Double((try run(ffprobe, ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path])).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard dur > 1 else { throw EngineError.other("Couldn't read the reference video") }
        let L = min(dur, seconds)

        // 1. Cuts: where the picture changes.
        progress("Finding the cuts")
        let sc = try run(ffmpeg, ["-hide_banner", "-t", String(L), "-i", path, "-an", "-vf", "scale=320:-2,select='gt(scene,0.28)',showinfo",
                                  "-f", "null", "-"], timeout: 1800)
        let cuts = dedupe(sc.stderr.components(separatedBy: "pts_time:").dropFirst().compactMap { Double($0.prefix { !$0.isWhitespace }) })
        let shotLens = shots(cuts: cuts, length: L)
        var ref = ReferenceStyle(path: path, analysedSeconds: L, cutsPerMinute: Double(cuts.count) / L * 60,
                                 medianShot: percentile(shotLens, 0.5) ?? L, shortShot: percentile(shotLens, 0.25) ?? L,
                                 longShot: percentile(shotLens, 0.75) ?? L)

        // 2. Speech: pace and pauses, from the sound itself (and Whisper for the words).
        progress("Listening to the pace")
        let wav = workDir + "/audio.wav"
        let x = try run(ffmpeg, ["-y", "-v", "error", "-t", String(L), "-i", path, "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", wav], timeout: 900)
        var transcript = ""
        var refWords: [Word] = []
        if x.status == 0, let samples = try? AudioAnalysis.readWav(wav), !samples.isEmpty {
            let a = AudioAnalysis.analyze(samples: samples)
            if let p = pauses(speech: a.speech, length: L) { ref.medianPause = p.median; ref.longPause = p.long }
            if let words = try? Transcriber.transcribe(wav: wav, workDir: workDir), words.count > 10 {
                ref.wordsPerMinute = Double(words.count) / L * 60
                transcript = words.prefix(220).map(\.text).joined(separator: " ")
                refWords = words
            }
        }
        // 3. Loudness.
        let lo = try run(ffmpeg, ["-hide_banner", "-nostats", "-t", String(L), "-i", path, "-vn", "-af", "ebur128", "-f", "null", "-"], timeout: 900)
        if let r = lo.stderr.range(of: "I:", options: .backwards) {
            ref.loudness = Double(lo.stderr[r.upperBound...].trimmingCharacters(in: .whitespaces).prefix { "-.0123456789".contains($0) })
        }

        // 4. Frames: 16 across the video, and a before/after pair for up to 8 cuts.
        progress("Looking at the frames")
        let sheet1 = workDir + "/sheet-overview.jpg", sheet2 = workDir + "/sheet-cuts.jpg"
        _ = try run(ffmpeg, ["-y", "-v", "error", "-t", String(L), "-i", path, "-vf", String(format: "fps=16/%.3f,scale=480:-2,tile=4x4", L),
                             "-frames:v", "1", "-q:v", "3", sheet1], timeout: 900)
        let pairDir = workDir + "/pairs"
        try? fm.removeItem(atPath: pairDir)
        try fm.createDirectory(atPath: pairDir, withIntermediateDirectories: true)
        let picked = stride(from: 0, to: cuts.count, by: max(1, cuts.count / 8)).prefix(8).map { cuts[$0] }
        var n = 0
        for c in picked {
            for t in [max(0, c - 0.25), c + 0.25] {
                n += 1
                _ = try run(ffmpeg, ["-y", "-v", "error", "-ss", String(format: "%.3f", t), "-i", path, "-frames:v", "1", "-vf", "scale=480:-2",
                                     "-q:v", "3", pairDir + String(format: "/p%02d.jpg", n)], timeout: 120)
            }
        }
        if n > 0 {
            _ = try run(ffmpeg, ["-y", "-v", "error", "-i", pairDir + "/p%02d.jpg", "-vf", "tile=4x4", "-frames:v", "1", "-q:v", "3", sheet2], timeout: 300)
        }

        // 4b. One frame per shot (up to 48), with what is said there: the reference's moves, one by one.
        let mids: [Double] = {
            var edges = [0.0] + cuts.filter { $0 > 0 && $0 < L } + [L]
            edges = Array(Set(edges)).sorted()
            let all = zip(edges, edges.dropFirst()).filter { $1 - $0 > 0.15 }.map { ($0 + $1) / 2 }
            guard all.count > 48 else { return all }
            return (0..<48).map { all[$0 * all.count / 48] }
        }()
        let shotDir = workDir + "/shots"
        try? fm.removeItem(atPath: shotDir)
        try fm.createDirectory(atPath: shotDir, withIntermediateDirectories: true)
        for (i, t) in mids.enumerated() {
            _ = try? run(ffmpeg, ["-y", "-v", "error", "-ss", String(format: "%.3f", t), "-i", path, "-frames:v", "1", "-vf", "scale=480:-2",
                                  "-q:v", "3", shotDir + String(format: "/s%02d.jpg", i + 1)], timeout: 120)
        }
        var shotSheets: [String] = []
        for k in 0..<Int((Double(mids.count) / 16).rounded(.up)) {
            let out = workDir + "/sheet-shots-\(k + 1).jpg"
            _ = try? run(ffmpeg, ["-y", "-v", "error", "-start_number", "\(k * 16 + 1)", "-i", shotDir + "/s%02d.jpg", "-frames:v", "1",
                                  "-vf", "tile=4x4:padding=4", "-q:v", "3", out], timeout: 300)
            if fm.fileExists(atPath: out) { shotSheets.append(out) }
        }
        let shotLines = mids.enumerated().map { i, t -> String in
            let said = refWords.filter { $0.end > t - 1.6 && $0.start < t + 1.6 }.map(\.text).joined(separator: " ")
            return String(format: "shot %d (sheet %d, #%d) at %.1fs: “%@”", i + 1, i / 16 + 1, i % 16 + 1, t, said)
        }.joined(separator: "\n")

        // 5. The AI describes what it sees.
        progress("Describing the look")
        let prompt = """
        You are a senior YouTube editor and motion designer. Study a reference video so another editor can copy its style.
        Read these images with the Read tool:
        - sheet-overview.jpg: 16 frames spread evenly over the first \(Int(L)) s, left to right, top to bottom.
        \(n > 0 ? "- sheet-cuts.jpg: \(n / 2) cuts, each as a pair (frame just before | frame just after), left to right, top to bottom." : "")
        \(shotSheets.enumerated().map { "- \(($0.element as NSString).lastPathComponent): shots \($0.offset * 16 + 1)–\(min(mids.count, $0.offset * 16 + 16)), one frame from the middle of each shot, left to right, top to bottom." }.joined(separator: "\n"))
        What is said during each shot:
        \(shotLines)
        Measured: \(ref.measured).
        What's said (start): \(transcript.isEmpty ? "(no speech found)" : transcript)

        Reply with ONLY this JSON:
        {"summary":"2-3 sentences: the overall style and energy, concrete enough to copy",
         "captions":"how on-screen captions/subtitles look and move (font weight, case, size, colour, outline, words per line, position, highlight of the spoken word), or \\"none\\"",
         "graphics":"the pop-ups, titles, stickers, arrows, zooms-on-text etc. they use, concretely, or \\"none\\"",
         "color":"grade and framing (warm/cool, contrast, saturation, how tight the shots are)",
         "music":"what the music seems to be doing (energy, genre, under speech or not) from what you can infer",
         "sound":"sound design you can infer (whooshes on cuts, pops on graphics) or \\"unknown\\"",
         "moves": ["every distinct editing move, in order, as one line each, so an editor can rebuild it on a DIFFERENT script: the kind of line that sets it off (e.g. 'when he lists three roles', 'on a big claim', 'when a person is named', 'when a place or the world is mentioned'), then exactly what is on screen and how to make it — stock footage of what (and any look on it: black and white, flicker, sepia), a designed graphic (split screen, card, quote bar, map, title, labels: layout, colours, type, how it moves in), a transition (whip, glitch, flash), sound (whoosh, pop, impact, glitch). Skip the channel's own logo or watermark."],
         "punchIns": true or false (are many cuts the SAME shot just zoomed in or out?),
         "punchZoom": typical zoom factor of those punch-ins, e.g. 1.15,
         "bestFrames": [up to 6 numbers 1-16 of overview frames that best show the captions and graphics]}
        """
        var ai: [String: Any] = [:]
        if let claude = Tools.find("claude") {
            let r = try run(claude, ["-p", "--output-format", "text", "--allowedTools", "Read", "--permission-mode", "acceptEdits"],
                            stdin: prompt, timeout: 900, cwd: workDir)
            if r.status == 0, let s = r.stdout.firstIndex(of: "{"), let e = r.stdout.lastIndex(of: "}"),
               let j = try? JSONSerialization.jsonObject(with: Data(r.stdout[s...e].utf8)) as? [String: Any] { ai = j }
        }
        ref.summary = ai["summary"] as? String ?? ""
        ref.captions = (ai["captions"] as? String).flatMap { $0.lowercased() == "none" ? nil : $0 } ?? ""
        ref.graphics = (ai["graphics"] as? String).flatMap { $0.lowercased() == "none" ? nil : $0 } ?? ""
        ref.color = ai["color"] as? String ?? ""
        ref.music = ai["music"] as? String ?? ""
        ref.sound = ai["sound"] as? String ?? ""
        ref.punchIns = ai["punchIns"] as? Bool ?? false
        ref.moves = (ai["moves"] as? [String])?.filter { !$0.isEmpty }
        if let z = ai["punchZoom"] as? Double { ref.punchZoom = min(1.5, max(1.05, z)) }
        if ref.summary.isEmpty { throw EngineError.other("The AI couldn't describe the reference (is Claude Code signed in?)") }

        // 6. Full-size frames for the graphics designer.
        let best = (ai["bestFrames"] as? [Int] ?? []).filter { (1...16).contains($0) }
        for (k, i) in (best.isEmpty ? [3, 8, 13] : Array(best.prefix(6))).enumerated() {
            let t = (Double(i) - 0.5) * L / 16
            let out = workDir + "/frame-\(k + 1).jpg"
            _ = try? run(ffmpeg, ["-y", "-v", "error", "-ss", String(format: "%.3f", t), "-i", path, "-frames:v", "1", "-vf", "scale=1280:-2",
                                  "-q:v", "2", out], timeout: 120)
            if fm.fileExists(atPath: out) { ref.frames.append(out) }
        }
        try? fm.removeItem(atPath: wav)
        return ref
    }
}

// MARK: - Punch-ins: the same shot, zoomed, to keep a talking head moving

/// From this moment of the footage on, the main picture is zoomed by `zoom` around (cx, cy) (0…1 of the frame).
public struct Punch: Codable, Equatable, Identifiable {
    public var id: String
    public var assetId: String
    public var source: Double
    public var zoom: Double
    public var cx: Double
    public var cy: Double
    /// Seconds the zoom takes to get there (eased); 0 = a hard punch on the cut.
    public var ramp: Double
    public init(id: String = "z" + UUID().uuidString.prefix(6).lowercased(), assetId: String, source: Double, zoom: Double,
                cx: Double = 0.5, cy: Double = 0.4, ramp: Double = 0) {
        self.id = id; self.assetId = assetId; self.source = source; self.zoom = zoom; self.cx = cx; self.cy = cy; self.ramp = ramp
    }
    enum CodingKeys: String, CodingKey { case id, assetId, source, zoom, cx, cy, ramp }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); assetId = try c.decode(String.self, forKey: .assetId)
        source = try c.decode(Double.self, forKey: .source); zoom = try c.decode(Double.self, forKey: .zoom)
        cx = try c.decodeIfPresent(Double.self, forKey: .cx) ?? 0.5; cy = try c.decodeIfPresent(Double.self, forKey: .cy) ?? 0.4
        ramp = try c.decodeIfPresent(Double.self, forKey: .ramp) ?? 0
    }
}

extension Project {
    /// The pause settings in force: matched to a reference, or the chosen pacing.
    public var feel: Feel { feelOverride ?? pacing.feel }

    public var placedPunches: [(punch: Punch, start: Double)] {
        punches.compactMap { z in timelineTime(asset: z.assetId, source: z.source).map { (z, $0) } }.sorted { $0.start < $1.start }
    }

    /// Zoom of the main picture at a timeline moment (zoom, cx, cy), easing through ramps.
    public func zoom(at t: Double, _ placed: [(punch: Punch, start: Double)]? = nil) -> (Double, Double, Double) {
        let ps = placed ?? placedPunches
        guard let k = ps.lastIndex(where: { $0.start <= t + 1e-6 }) else { return (1, 0.5, 0.4) }
        let z = ps[k].punch
        let prev = k > 0 ? ps[k - 1].punch : Punch(assetId: "", source: 0, zoom: 1, cx: z.cx, cy: z.cy)
        guard z.ramp > 0.01 else { return (z.zoom, z.cx, z.cy) }
        let f = min(1, max(0, (t - ps[k].start) / z.ramp))
        let e = f < 0.5 ? 4 * f * f * f : 1 - pow(-2 * f + 2, 3) / 2          // ease in-out (cubic)
        return (prev.zoom + (z.zoom - prev.zoom) * e, prev.cx + (z.cx - prev.cx) * e, prev.cy + (z.cy - prev.cy) * e)
    }
}

public enum Punches {
    /// Picks moments to punch in and out so shots last about `every` seconds: on jump cuts first (a zoom hides
    /// the jump), else at a pause between words; never mid-word. Angle changes reset to the wide.
    public enum Motion: String { case cut, smooth, push }

    /// `motion`: cut = hard punches; smooth = eased 0.35 s zooms (hard on jump cuts, where a cut hides the jump);
    /// push = slow creeping push-ins that last the whole stretch, released on the next cut.
    public static func plan(_ p: Project, _ an: [String: MediaAnalysis], every: Double, zoom: Double, motion: Motion = .cut) -> [Punch] {
        guard every > 0.6, zoom > 1.01 else { return [] }
        struct Cand { var t: Double; var asset: String; var source: Double; var jump: Bool; var angle: Bool }
        var cands: [Cand] = []
        var t = 0.0
        for (i, c) in p.clips.enumerated() {
            if i > 0 {
                let prev = p.clips[i - 1]
                let angle = prev.videoAsset != c.videoAsset
                cands.append(Cand(t: t, asset: c.assetId, source: c.srcIn, jump: !angle, angle: angle))
            }
            t += c.duration
        }
        // Word starts after a pause, inside clips.
        for e in StoryWords(p, an).entries {
            guard let at = p.timelineTime(asset: e.assetId, source: e.word.start) else { continue }
            cands.append(Cand(t: at, asset: e.assetId, source: e.word.start, jump: false, angle: false))
        }
        cands.sort { $0.t < $1.t }
        var out: [Punch] = []
        var last = 0.0, zoomed = false
        var i = 0
        while i < cands.count {
            let c = cands[i]
            if c.angle {                                   // a camera change is a cut already: back to the wide
                if zoomed { out.append(Punch(assetId: c.asset, source: c.source, zoom: 1)); zoomed = false }
                last = c.t; i += 1; continue
            }
            if c.t - last < every * 0.7 { i += 1; continue }
            // Best moment in the window: a jump cut if there is one, else the one nearest the target.
            let window = cands[i...].prefix { $0.t <= last + every * 1.5 && !$0.angle }
            let pick = window.first(where: \.jump) ?? window.min { abs($0.t - last - every) < abs($1.t - last - every) } ?? c
            zoomed.toggle()
            var ramp = 0.0
            if motion == .smooth && !pick.jump { ramp = 0.35 }
            if motion == .push && zoomed {
                // Creep in until the next stop (about one interval), so the shot never sits still.
                ramp = every
            }
            out.append(Punch(assetId: pick.asset, source: pick.source, zoom: zoomed ? zoom : 1, ramp: ramp))
            last = pick.t
            i = (cands.firstIndex { $0.t > pick.t + 1e-6 }) ?? cands.count
        }
        return out
    }

    /// Points each zoom at whoever is talking over the next ~2 s (the face whose mouth moves most there),
    /// so a punch-in tightens on the speaker instead of the middle of the frame.
    public static func aim(_ p: inout Project, faces: [String: FaceActivity.Track]) {
        for i in p.punches.indices where p.punches[i].zoom > 1.001 {
            let z = p.punches[i]
            guard let c = p.clips.first(where: { $0.assetId == z.assetId && z.source >= $0.srcIn - 1e-6 && z.source < $0.srcOut }),
                  let track = faces[c.videoAsset] else { continue }
            let vt = c.videoStart + (z.source - c.srcIn)
            let i0 = max(0, Int(vt * track.fps)), i1 = min(track.frames.count, Int((vt + 2.0) * track.fps) + 1)
            guard i1 - i0 >= 2 else { continue }
            var bins: [Int: [FaceActivity.Face]] = [:]
            for f in track.frames[i0..<i1] { for face in f { bins[Int(face.x * 10), default: []].append(face) } }
            func liveliness(_ v: [FaceActivity.Face]) -> Double {
                let d = zip(v, v.dropFirst()).map { min(0.05, abs(Double($1.open - $0.open))) }
                return d.isEmpty ? 0 : d.reduce(0, +) / Double(d.count) + Double(v.count) * 1e-4
            }
            guard let best = bins.values.filter({ $0.count >= max(2, (i1 - i0) / 3) }).max(by: { liveliness($0) < liveliness($1) }) else { continue }
            let x = best.map { Double($0.x) }.reduce(0, +) / Double(best.count)
            let y = best.map { Double($0.y) }.reduce(0, +) / Double(best.count)   // Vision: origin bottom-left
            p.punches[i].cx = min(0.9, max(0.1, x))
            p.punches[i].cy = min(0.85, max(0.15, 1 - y))
        }
    }

    /// The transform that zooms a rendered frame by `zoom` around (cx, cy), staying fully covered.
    public static func transform(_ z: (Double, Double, Double), renderSize: CGSize) -> CGAffineTransform {
        let (zoom, cx, cy) = z
        guard zoom > 1.001 else { return .identity }
        let px = renderSize.width * cx, py = renderSize.height * cy
        return CGAffineTransform(translationX: -px, y: -py).concatenating(CGAffineTransform(scaleX: zoom, y: zoom))
            .concatenating(CGAffineTransform(translationX: px, y: py))
    }
}

/// Applying a reference to an edit: pauses, punch-ins and the house style for graphics and captions.
public enum StyleMatch {
    public static func apply(_ ref: ReferenceStyle, to p: inout Project, _ an: [String: MediaAnalysis]) -> [String] {
        var notes: [String] = []
        p.reference = ref
        if let f = ref.feel {
            p.feelOverride = f
            ProjectEditor.replan(&p, an)
            notes.append(String(format: "Pauses cut to match: up to %.2f s kept, %.2f s / %.2f s of room either side", f.maxPause, f.tail, f.lead))
        } else {
            notes.append("Couldn't measure the reference's pauses (music under the voice); kept your pacing")
        }
        // Punch-ins only when the reference itself zooms. Short shots alone are no reason: they usually come from
        // cuts to other angles, screens or B-roll, and zooming a talking head to imitate them makes it jumpy.
        if ref.punchIns {
            let every = max(1.2, ref.medianShot * 1.1)
            p.punches = Punches.plan(p, an, every: every, zoom: ref.punchZoom)
            notes.append(String(format: "%d punch-in zooms like the reference's (about every %.1f s, %.0f%%)", p.punches.count, every, (ref.punchZoom - 1) * 100))
        } else {
            notes.append("The reference doesn't zoom, so your punch-ins are left as they are" + (p.punches.isEmpty ? " (none)" : " (\(p.punches.count))"))
        }
        // The reference's look becomes the house style only when there isn't one of the editor's own.
        if p.brand.style.isEmpty || p.brand.isFromReference {
            p.brand.style = ref.designBrief
            notes.append("New graphics and captions will follow the reference's look")
        } else {
            notes.append("Kept your house style for graphics; the reference guides pacing and how much goes on screen")
        }
        if !ref.music.isEmpty { notes.append("Music in the reference: \(ref.music)") }
        return notes
    }
}
