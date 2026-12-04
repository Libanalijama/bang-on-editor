import Foundation

/// Finds the parts of a take that are not the performance: false starts, earlier takes of a line
/// said again, and off-script chatter. Uses an AI read of the transcript, checked against a
/// deterministic repeated-line detector, so a missing or bad AI answer never silently passes.
public enum FlubDetector {
    public struct Finding: Codable, Equatable {
        public var from: Int      // first word index removed
        public var to: Int        // last word index removed (inclusive)
        public var reason: CutReason
        public var note: String
    }

    public struct Report {
        public var findings: [Finding]
        public var provider: String?      // which AI answered, nil if none did
        public var aiError: String?
    }

    public static func detect(words: [Word], useAI: Bool = true) -> Report {
        let repeats = repeatedTakes(words)
        guard useAI, !words.isEmpty else { return Report(findings: repeats, provider: nil, aiError: useAI ? nil : "AI turned off") }

        let prompt = buildPrompt(words)
        var lastError: String? = nil
        for provider in ["claude", "codex"] {
            do {
                if let found = try ask(provider: provider, prompt: prompt, wordCount: words.count) {
                    // Keep anything the deterministic detector is sure of that the AI missed.
                    var all = found
                    for r in repeats where !all.contains(where: { $0.from <= r.to && r.from <= $0.to }) { all.append(r) }
                    return Report(findings: all.sorted { $0.from < $1.from }, provider: provider, aiError: nil)
                }
                lastError = "\(provider) gave no usable answer"
            } catch {
                lastError = "\(provider): \(error.localizedDescription)"
            }
        }
        return Report(findings: repeats, provider: nil, aiError: lastError)
    }

    // MARK: - AI

    static func buildPrompt(_ words: [Word]) -> String {
        var lines: [String] = []
        var line = ""
        for (i, w) in words.enumerated() {
            if i > 0 {
                let gap = w.start - words[i - 1].end
                if gap >= 0.5 { line += String(format: " ⟨pause %.1fs⟩", gap) }
            }
            line += " [\(i)]\(w.text)"
            if line.count > 220 { lines.append(line); line = "" }
        }
        if !line.isEmpty { lines.append(line) }

        return """
        You are the assistant editor on a talking-to-camera shoot. Below is a raw take, transcribed by Whisper \
        (it mishears some words; ignore spelling). Each word has its index in brackets. Long pauses are marked.

        Find the parts that are not the intended performance, so the editor can cut them:
        - false_start: the speaker starts a line, stops, and restarts it. Remove the abandoned attempt.
        - repeated_take: a line (or several) is delivered, then delivered again. Keep the LAST complete delivery, \
        remove the earlier one(s).
        - off_script: talk that is not part of the piece: chatter before or after the take, reactions to mistakes, \
        talking to crew ("yeah that's fine", "go again", "is it rolling").
        - filler: a standalone um/uh/er between phrases (not words inside a sentence).
        - An unfinished line right before off-script talk or the end of the take (the speaker trails off, \
        then says "yeah that's fine", "cut", etc.) is a false_start. Remove it together with the chatter.

        Be careful:
        - Lines like "let me say that again" can be part of the script. Only call something a retake if the \
        content is actually repeated.
        - When unsure, keep it. Never remove content because it could be tighter; pacing is handled elsewhere.
        - A removal is a run of consecutive words. Use the smallest run that removes the problem.

        Reply with ONLY this JSON, no other text:
        {"remove":[{"from":<first index>,"to":<last index>,"reason":"false_start|repeated_take|off_script|filler","note":"<10 words max why>"}]}
        If nothing needs removing, reply {"remove":[]}.

        TRANSCRIPT:
        \(lines.joined(separator: "\n"))
        """
    }

    static func ask(provider: String, prompt: String, wordCount: Int) throws -> [Finding]? {
        let raw: String
        if provider == "claude" {
            guard let claude = Tools.find("claude") else { throw EngineError.toolMissing("claude") }
            let r = try run(claude, ["-p", "--output-format", "text", "--tools", ""], stdin: prompt, timeout: 240, cwd: NSTemporaryDirectory())
            guard r.status == 0 else { throw EngineError.toolFailed("claude", r.status, r.stderr) }
            raw = r.stdout
        } else {
            guard let codex = Tools.find("codex") else { throw EngineError.toolMissing("codex") }
            let out = NSTemporaryDirectory() + "boe_codex_\(UUID().uuidString).txt"
            let r = try run(codex, ["exec", "--skip-git-repo-check", "-o", out, prompt], timeout: 300, cwd: NSTemporaryDirectory())
            guard r.status == 0 else { throw EngineError.toolFailed("codex", r.status, r.stderr) }
            raw = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
            try? FileManager.default.removeItem(atPath: out)
        }
        return parseAnswer(raw, wordCount: wordCount)
    }

    static func parseAnswer(_ raw: String, wordCount: Int) -> [Finding]? {
        guard let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}") else { return nil }
        struct Ans: Decodable {
            struct R: Decodable { var from: Int; var to: Int; var reason: String; var note: String? }
            var remove: [R]
        }
        guard let ans = try? JSONDecoder().decode(Ans.self, from: Data(raw[a...b].utf8)) else { return nil }
        var out: [Finding] = []
        for r in ans.remove {
            guard r.from >= 0, r.to < wordCount, r.from <= r.to else { continue }
            let reason: CutReason
            switch r.reason {
            case "false_start": reason = .falseStart
            case "repeated_take": reason = .repeatedTake
            case "filler": reason = .filler
            default: reason = .offScript
            }
            out.append(Finding(from: r.from, to: r.to, reason: reason, note: r.note ?? ""))
        }
        // Refuse answers that would gut the take; that's a misread, not an edit.
        let removedWords = Set(out.flatMap { Array($0.from...$0.to) }).count
        if wordCount > 20 && Double(removedWords) > 0.6 * Double(wordCount) { return nil }
        return out
    }

    // MARK: - Deterministic repeated-line check

    static func norm(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// A run of 4+ words said again within 25 s, where the first delivery was abandoned or redone:
    /// the earlier delivery (and anything between it and the redo) is an earlier take.
    static func repeatedTakes(_ words: [Word]) -> [Finding] {
        let n = words.map { norm($0.text) }
        var out: [Finding] = []
        var i = 0
        while i < n.count {
            var best: (j: Int, len: Int)? = nil
            var j = i + 1
            while j < n.count && words[j].start - words[i].start < 25 {
                var len = 0
                while i + len < j && j + len < n.count && !n[i + len].isEmpty && n[i + len] == n[j + len] { len += 1 }
                if len >= 4, len > (best?.len ?? 0) { best = (j, len) }
                j += 1
            }
            if let b = best, b.j - (i + b.len) <= 4 {
                out.append(Finding(from: i, to: b.j - 1, reason: .repeatedTake,
                                   note: "Line said again at \(formatTime(words[b.j].start))"))
                i = b.j
            } else { i += 1 }
        }
        return out
    }
}
