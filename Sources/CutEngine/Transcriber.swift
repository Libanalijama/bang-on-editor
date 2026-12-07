import Foundation

/// Local, private transcription with whisper.cpp. Nothing leaves the Mac.
public enum Transcriber {
    public static func transcribe(wav: String, workDir: String) throws -> [Word] {
        let whisper = try Tools.require("whisper-cli")
        guard let model = Tools.whisperModel else {
            throw EngineError.other("No Whisper model found. Put ggml-small.en.bin (or another ggml Whisper model) in ~/Library/Application Support/BangOnEditor/models/")
        }
        let prefix = (workDir as NSString).appendingPathComponent("whisper")
        let r = try run(whisper, ["-m", model, "-f", wav, "-ojf", "-of", prefix, "-ml", "1", "--split-on-word", "-np"],
                        timeout: 3600)
        if r.status != 0 { throw EngineError.toolFailed("whisper-cli", r.status, r.stderr) }
        let data = try Data(contentsOf: URL(fileURLWithPath: prefix + ".json"))
        return try parse(data)
    }

    struct WJson: Decodable {
        struct Seg: Decodable {
            struct Off: Decodable { var from: Int; var to: Int }
            var offsets: Off
            var text: String
        }
        var transcription: [Seg]
    }

    static func parse(_ data: Data) throws -> [Word] {
        let j = try JSONDecoder().decode(WJson.self, from: data)
        var words: [Word] = []
        for s in j.transcription {
            let t = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || (t.hasPrefix("[") && t.hasSuffix("]")) || (t.hasPrefix("(") && t.hasSuffix(")")) { continue }
            words.append(Word(text: t, start: Double(s.offsets.from) / 1000, end: Double(s.offsets.to) / 1000))
        }
        return words
    }

    /// Whisper stretches a word's end across the silence after it, and sometimes starts a word early.
    /// Pull each word onto the speech the audio actually contains.
    public static func align(_ words: [Word], to speech: [TimeSpan]) -> [Word] {
        var out = words
        for i in out.indices {
            var w = out[i]
            // The sound this word belongs to: the span at (or just after) its start, plus spans that follow
            // with only stop-consonant-sized gaps, never past Whisper's own end.
            guard let firstIdx = speech.firstIndex(where: { $0.end > w.start - 0.03 }) else { out[i] = w; continue }
            if speech[firstIdx].start >= w.end {
                // Whisper put the whole word in silence. It was said at the next sound (if that's close).
                if speech[firstIdx].start - w.end < 2.0 {
                    let len = min(w.end - w.start, speech[firstIdx].duration)
                    w.start = speech[firstIdx].start
                    w.end = w.start + max(0.05, len)
                }
                out[i] = w; continue
            }
            var lastIdx = firstIdx
            while lastIdx + 1 < speech.count, speech[lastIdx + 1].start < w.end,
                  speech[lastIdx + 1].start - speech[lastIdx].end < 0.25 { lastIdx += 1 }
            if !speech[firstIdx].contains(w.start) { w.start = min(speech[firstIdx].start, w.end - 0.05) }
            if !speech[lastIdx].contains(w.end) && w.end > speech[lastIdx].end { w.end = max(w.start + 0.05, speech[lastIdx].end) }
            out[i] = w
        }
        return out
    }
}
