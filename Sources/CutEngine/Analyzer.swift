import Foundation

/// Runs the whole first pass on a file: measure audio, transcribe, find flubs, plan the cut.
/// Results are cached per file in the project's folder, so re-planning (e.g. a pacing change) is instant.
public final class Analyzer {
    public enum Stage: String {
        case probing = "Reading the file"
        case audio = "Measuring the audio"
        case transcribing = "Transcribing"
        case flubs = "Finding false starts and retakes"
        case planning = "Building the cut"
        case done = "Done"
    }

    public let projectDir: String
    public var progress: ((Stage) -> Void)?
    public var useAI = true

    public init(projectDir: String) {
        self.projectDir = projectDir
        try? FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
    }

    public struct Output {
        public var asset: MediaAsset
        public var analysis: MediaAnalysis
        public var flubs: FlubDetector.Report
        public var plan: CutPlanner.Plan
        public var timings: [String: Double]
    }

    func cacheDir(_ asset: MediaAsset) -> String {
        let d = (projectDir as NSString).appendingPathComponent("cache/\(asset.id)")
        try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        return d
    }

    /// `transcribe: false` only measures the sound (enough to sync an extra camera angle); a later call
    /// with `transcribe: true` adds the transcript, reusing the measured audio.
    public func analyze(path: String, pacing: Pacing, reuseCache: Bool = true, transcribe: Bool = true) async throws -> Output {
        var timings: [String: Double] = [:]
        func timed<T>(_ key: String, _ f: () throws -> T) rethrows -> T {
            let t0 = Date(); defer { timings[key] = Date().timeIntervalSince(t0) }; return try f()
        }

        progress?(.probing)
        let t0 = Date()
        let asset = try await MediaProbe.probe(path: path)
        timings["probe"] = Date().timeIntervalSince(t0)
        let dir = cacheDir(asset)
        let analysisPath = (dir as NSString).appendingPathComponent("analysis.json")
        let flubPath = (dir as NSString).appendingPathComponent("flubs.json")

        var analysis: MediaAnalysis
        let wav = (dir as NSString).appendingPathComponent("audio16k.wav")
        if reuseCache, let d = FileManager.default.contents(atPath: analysisPath),
           let cached = try? JSONDecoder().decode(MediaAnalysis.self, from: d),
           cached.transcribed != false || !transcribe {
            analysis = cached
        } else if reuseCache, let d = FileManager.default.contents(atPath: analysisPath),
                  var cached = try? JSONDecoder().decode(MediaAnalysis.self, from: d), FileManager.default.fileExists(atPath: wav) {
            // Sound already measured; add the transcript.
            progress?(.transcribing)
            let raw = try timed("transcribe") { try Transcriber.transcribe(wav: wav, workDir: dir) }
            cached.words = Transcriber.align(raw, to: cached.speech)
            cached.transcribed = true
            analysis = cached
            try JSONEncoder().encode(analysis).write(to: URL(fileURLWithPath: analysisPath))
        } else {
            progress?(.audio)
            try timed("extractAudio") { try AudioAnalysis.extractWav(from: path, to: wav) }
            let samples = try AudioAnalysis.readWav(wav)
            let a = timed("envelope") { AudioAnalysis.analyze(samples: samples) }
            var aligned: [Word] = []
            if transcribe {
                progress?(.transcribing)
                let raw = try timed("transcribe") { try Transcriber.transcribe(wav: wav, workDir: dir) }
                aligned = Transcriber.align(raw, to: a.speech)
            }
            analysis = MediaAnalysis(assetId: asset.id, envelope: a.envelope, hop: AudioAnalysis.hop,
                                     noiseFloorDb: a.noiseFloorDb, speechLevelDb: a.speechLevelDb,
                                     thresholdDb: a.thresholdDb, speech: a.speech, words: aligned,
                                     transcribed: transcribe ? nil : false)
            try JSONEncoder().encode(analysis).write(to: URL(fileURLWithPath: analysisPath))
        }

        var report: FlubDetector.Report
        struct CachedFlubs: Codable { var findings: [FlubDetector.Finding]; var provider: String?; var aiError: String? }
        if analysis.transcribed == false {
            report = FlubDetector.Report(findings: [], provider: nil, aiError: nil)
        } else if reuseCache, let d = FileManager.default.contents(atPath: flubPath),
           let c = try? JSONDecoder().decode(CachedFlubs.self, from: d), c.provider != nil || !useAI {
            report = FlubDetector.Report(findings: c.findings, provider: c.provider, aiError: c.aiError)
        } else {
            progress?(.flubs)
            let words = analysis.words
            let ai = useAI
            report = timed("flubs") { FlubDetector.detect(words: words, useAI: ai) }
            try? JSONEncoder().encode(CachedFlubs(findings: report.findings, provider: report.provider, aiError: report.aiError))
                .write(to: URL(fileURLWithPath: flubPath))
        }

        progress?(.planning)
        let plan = timed("plan") { CutPlanner.plan(asset: asset, analysis: analysis, findings: report.findings, pacing: pacing) }
        progress?(.done)
        return Output(asset: asset, analysis: analysis, flubs: report, plan: plan, timings: timings)
    }

    /// The measured 16 kHz sound of a clip (for sample-accurate sync).
    public func samples(_ asset: MediaAsset) -> [Float]? {
        try? AudioAnalysis.readWav((cacheDir(asset) as NSString).appendingPathComponent("audio16k.wav"))
    }

    public func faces(_ asset: MediaAsset, progress: ((Double) -> Void)? = nil) throws -> FaceActivity.Track {
        let dir = cacheDir(asset)
        if let t = FaceActivity.load(dir) { return t }
        let t = try FaceActivity.measure(path: asset.path, duration: asset.duration, progress: progress)
        FaceActivity.save(t, dir)
        return t
    }

    public func loadAnalysis(_ asset: MediaAsset) -> MediaAnalysis? {
        let p = (cacheDir(asset) as NSString).appendingPathComponent("analysis.json")
        guard let d = FileManager.default.contents(atPath: p) else { return nil }
        return try? JSONDecoder().decode(MediaAnalysis.self, from: d)
    }
}

/// Checks an edit against the audio: every cut must sit in silence, and no word may be clipped.
public enum EditCheck {
    public struct Report: CustomStringConvertible {
        public var cuts: Int
        public var keptDuration: Double
        public var removedDuration: Double
        public var loudCutPoints: [(time: Double, db: Float)]
        public var clippedWords: [(word: Word, keptFraction: Double)]
        public var longestKeptPause: Double
        public var description: String {
            var s = String(format: "%d cuts · kept %.2fs · removed %.2fs\n", cuts, keptDuration, removedDuration)
            s += "Cut points above the silence threshold: \(loudCutPoints.count)\n"
            for c in loudCutPoints { s += String(format: "   %@  %.1f dB\n", formatTime(c.time), c.db) }
            s += "Words partly cut: \(clippedWords.count)\n"
            for c in clippedWords { s += String(format: "   “%@” at %@ (%.0f%% kept)\n", c.word.text, formatTime(c.word.start), c.keptFraction * 100) }
            s += String(format: "Longest pause left in: %.2fs\n", longestKeptPause)
            return s
        }
    }

    public static func check(clips: [Clip], analysis: MediaAnalysis, duration: Double) -> Report {
        // Pieces that continue straight on in the sound (a multicam angle change) are one stretch, not a cut.
        var kept: [TimeSpan] = []
        for k in clips.map({ TimeSpan($0.srcIn, $0.srcOut) }).sorted(by: { $0.start < $1.start }) {
            if let last = kept.last, abs(k.start - last.end) < 1e-6 { kept[kept.count - 1].end = k.end } else { kept.append(k) }
        }
        var loud: [(Double, Float)] = []
        // Look at the audio just inside each edit point (one 10 ms frame either side).
        for k in kept {
            for (t, inside) in [(k.start, TimeSpan(k.start, k.start + 0.02)), (k.end, TimeSpan(k.end - 0.02, k.end))]
            where t > 0.001 && t < duration - 0.001 {
                let db = AudioAnalysis.peakDb(analysis.envelope, inside)
                if db >= analysis.thresholdDb { loud.append((t, db)) }
            }
        }
        // A word is clipped if part, but not all, of its sound is kept.
        var clipped: [(Word, Double)] = []
        for w in analysis.words {
            let sounding = analysis.speech.compactMap { s -> TimeSpan? in
                let a = max(s.start, w.start), b = min(s.end, w.end)
                return b > a ? TimeSpan(a, b) : nil
            }
            let total = sounding.reduce(0) { $0 + $1.duration }
            guard total > 0.02 else { continue }
            let keptAmt = sounding.reduce(0.0) { acc, s in
                acc + kept.reduce(0.0) { $0 + max(0, min($1.end, s.end) - max($1.start, s.start)) }
            }
            let frac = keptAmt / total
            if frac > 0.05 && frac < 0.95 { clipped.append((w, frac)) }
        }
        // Longest silence left inside the edit.
        var longest = 0.0
        for k in kept {
            let inner = analysis.speech.filter { $0.overlaps(k) }
            for (a, b) in zip(inner, inner.dropFirst()) {
                longest = max(longest, min(b.start, k.end) - max(a.end, k.start))
            }
        }
        let keptDur = kept.reduce(0) { $0 + $1.duration }
        return Report(cuts: max(0, kept.count - 1), keptDuration: keptDur, removedDuration: duration - keptDur,
                      loudCutPoints: loud, clippedWords: clipped, longestKeptPause: longest)
    }
}
