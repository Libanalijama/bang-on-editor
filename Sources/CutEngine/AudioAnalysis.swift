import Foundation

/// Measures the real audio: where there is sound and where there is room tone.
/// Cut points come from this, never from transcript timings alone (Whisper's word ends
/// often run on through the silence after them).
public enum AudioAnalysis {
    public static let sampleRate = 16000
    public static let hop = 0.01          // 10 ms per envelope value
    static let window = 0.02              // 20 ms RMS window

    /// Extracts mono 16 kHz audio for analysis and transcription.
    public static func extractWav(from media: String, to wav: String) throws {
        let ffmpeg = try Tools.require("ffmpeg")
        let r = try run(ffmpeg, ["-y", "-v", "error", "-i", media, "-vn", "-ac", "1", "-ar", "\(sampleRate)",
                                 "-c:a", "pcm_s16le", wav], timeout: 1800)
        if r.status != 0 { throw EngineError.toolFailed("ffmpeg", r.status, r.stderr) }
    }

    public static func readWav(_ path: String) throws -> [Float] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        // Find the "data" chunk instead of assuming a 44-byte header.
        var offset = 12
        var dataStart = -1, dataLen = 0
        while offset + 8 <= data.count {
            let id = String(decoding: data[offset..<offset + 4], as: UTF8.self)
            let len = Int(data[offset + 4]) | Int(data[offset + 5]) << 8 | Int(data[offset + 6]) << 16 | Int(data[offset + 7]) << 24
            if id == "data" { dataStart = offset + 8; dataLen = min(len, data.count - dataStart); break }
            offset += 8 + len + (len & 1)
        }
        guard dataStart >= 0 else { throw EngineError.other("Could not read the extracted audio") }
        let count = dataLen / 2
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let p = raw.baseAddress!.advanced(by: dataStart).assumingMemoryBound(to: Int16.self)
            for i in 0..<count { out[i] = Float(Int16(littleEndian: p[i])) / 32768 }
        }
        return out
    }

    public struct Result {
        public var envelope: [Float]
        public var noiseFloorDb: Float
        public var speechLevelDb: Float
        public var thresholdDb: Float
        public var speech: [TimeSpan]
    }

    public static func analyze(samples: [Float]) -> Result {
        let hopN = Int(Double(sampleRate) * hop)
        let winN = Int(Double(sampleRate) * window)
        let frames = max(0, (samples.count - winN) / hopN + 1)
        var env = [Float](repeating: -100, count: frames)
        samples.withUnsafeBufferPointer { s in
            for f in 0..<frames {
                let start = f * hopN
                var sum: Float = 0
                for i in start..<(start + winN) { sum += s[i] * s[i] }
                let rms = sqrt(sum / Float(winN))
                env[f] = rms > 1e-7 ? 20 * log10(rms) : -140
            }
        }
        let sorted = env.sorted()
        func pct(_ p: Double) -> Float { sorted.isEmpty ? -100 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        let floor = pct(0.10)
        let speech = pct(0.90)
        // Sit the threshold 40% of the way from room tone to speech, at least 8 dB above room tone.
        // Pads around every cut protect soft word endings that dip below it.
        let threshold = floor + max(8, 0.40 * (speech - floor))

        // Raw runs above threshold.
        var spans: [TimeSpan] = []
        var runStart: Int? = nil
        for f in 0..<frames {
            let loud = env[f] >= threshold
            if loud && runStart == nil { runStart = f }
            if !loud, let s = runStart { spans.append(TimeSpan(Double(s) * hop, Double(f) * hop + window)); runStart = nil }
        }
        if let s = runStart { spans.append(TimeSpan(Double(s) * hop, Double(frames) * hop + window)) }

        // Bridge tiny dips inside words (stop consonants), then drop isolated clicks.
        var merged: [TimeSpan] = []
        for sp in spans {
            if var last = merged.last, sp.start - last.end < 0.12 {
                last.end = max(last.end, sp.end); merged[merged.count - 1] = last
            } else { merged.append(sp) }
        }
        let cleaned = merged.filter { $0.duration >= 0.07 }
        return Result(envelope: env, noiseFloorDb: floor, speechLevelDb: speech, thresholdDb: threshold, speech: cleaned)
    }

    /// Loudest point (dB) inside a span of the envelope.
    public static func peakDb(_ env: [Float], _ span: TimeSpan) -> Float {
        let a = max(0, Int(span.start / hop)), b = min(env.count, Int(ceil(span.end / hop)))
        guard a < b else { return -140 }
        return env[a..<b].max() ?? -140
    }
}
