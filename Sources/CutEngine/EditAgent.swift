import Foundation

/// Plain-English editing. The editor says what they want in their own words; the agent reads the
/// transcript and the current cut, and answers with edit operations the engine checks and applies
/// as one undoable change. Questions get answers, ideas come back as suggestions to apply or not.
public enum EditAgent {
    // MARK: Conversation

    public struct Turn: Codable, Equatable, Identifiable {
        public var id = UUID().uuidString
        public var role: String            // "user" or "editor"
        public var text: String
        public var at = Date()
        /// What was done (editor turns), in words the next request can refer back to.
        public var applied: [String] = []
        /// Operations offered but not applied (suggestions), so they can be applied with one click.
        public var suggested: [Operation] = []
        public var question: String?
        public var options: [String] = []
        public var mode: String?
        public var failed = false
        /// Source time of the first thing this change touched, for "play it".
        public var previewAt: Double?
        /// What the suggestion would do, worked out when it was made (the edit may change after).
        public var suggestedPreview: [String] = []
        public var suggestedDuration: Double?
        public init(role: String, text: String) { self.role = role; self.text = text }

        /// Tolerates fields added later, so an older chat.json still opens.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
            role = try c.decode(String.self, forKey: .role)
            text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
            at = try c.decodeIfPresent(Date.self, forKey: .at) ?? Date()
            applied = try c.decodeIfPresent([String].self, forKey: .applied) ?? []
            suggested = try c.decodeIfPresent([Operation].self, forKey: .suggested) ?? []
            question = try c.decodeIfPresent(String.self, forKey: .question)
            options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
            mode = try c.decodeIfPresent(String.self, forKey: .mode)
            failed = try c.decodeIfPresent(Bool.self, forKey: .failed) ?? false
            previewAt = try c.decodeIfPresent(Double.self, forKey: .previewAt)
            suggestedPreview = try c.decodeIfPresent([String].self, forKey: .suggestedPreview) ?? []
            suggestedDuration = try c.decodeIfPresent(Double.self, forKey: .suggestedDuration)
        }
    }

    public struct Context {
        public var project: Project
        public var analysis: MediaAnalysis
        public var playhead: Double          // timeline seconds
        public var selection: ClosedRange<Int>?
        public var selectedClipID: String?
        public var history: [Turn]
        public init(project: Project, analysis: MediaAnalysis, playhead: Double, selection: ClosedRange<Int>?,
                    selectedClipID: String?, history: [Turn]) {
            self.project = project; self.analysis = analysis; self.playhead = playhead
            self.selection = selection; self.selectedClipID = selectedClipID; self.history = history
        }
    }

    // MARK: Operations

    public struct Operation: Codable, Equatable {
        public var op: String
        public var from: Int?
        public var to: Int?
        public var id: String?
        public var pacing: String?
        public var index: Int?
        public var note: String?
        public init(op: String, from: Int? = nil, to: Int? = nil, id: String? = nil, pacing: String? = nil, index: Int? = nil, note: String? = nil) {
            self.op = op; self.from = from; self.to = to; self.id = id; self.pacing = pacing; self.index = index; self.note = note
        }
    }

    public struct Answer {
        public var reply: String
        public var mode: String              // apply | suggest | answer | ask
        public var operations: [Operation]
        public var question: String?
        public var options: [String]
        public var provider: String
        public init(reply: String, mode: String, operations: [Operation], question: String?, options: [String], provider: String) {
            self.reply = reply; self.mode = mode; self.operations = operations; self.question = question
            self.options = options; self.provider = provider
        }
    }

    public struct Outcome {
        public var project: Project
        public var applied: [String]          // one line per change, plain English
        public var rejected: [String]         // operations that were invalid and skipped
        public var seekWord: Int?             // move the playhead here
        public var undo = false               // the editor asked to undo the last change
        public var previewAt: Double?         // source time of the first change
    }

    // MARK: Ask

    public static func ask(_ request: String, context: Context) throws -> Answer {
        let prompt = buildPrompt(request, context)
        var errors: [String] = []
        for provider in ["claude", "codex"] {
            do {
                let raw = try callModel(provider, prompt)
                if let a = parse(raw, provider: provider) { return a }
                errors.append("\(provider): unreadable answer")
            } catch { errors.append("\(provider): \(error.localizedDescription)") }
        }
        throw EngineError.toolFailed("AI", 1, errors.joined(separator: "; "))
    }

    static func callModel(_ provider: String, _ prompt: String) throws -> String {
        if provider == "claude" {
            guard let claude = Tools.find("claude") else { throw EngineError.toolMissing("claude") }
            let r = try run(claude, ["-p", "--output-format", "text", "--tools", ""], stdin: prompt, timeout: 180, cwd: NSTemporaryDirectory())
            guard r.status == 0 else { throw EngineError.toolFailed("claude", r.status, r.stderr) }
            return r.stdout
        }
        guard let codex = Tools.find("codex") else { throw EngineError.toolMissing("codex") }
        let out = NSTemporaryDirectory() + "boe_codex_\(UUID().uuidString).txt"
        let r = try run(codex, ["exec", "--skip-git-repo-check", "-o", out, prompt], timeout: 240, cwd: NSTemporaryDirectory())
        guard r.status == 0 else { throw EngineError.toolFailed("codex", r.status, r.stderr) }
        defer { try? FileManager.default.removeItem(atPath: out) }
        return (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
    }

    // MARK: Prompt

    /// Short ids for the removals worth naming (not plain pauses), in source order.
    public static func namedCuts(_ p: Project) -> [(id: String, r: RemovedRange)] {
        p.removed.filter { $0.reason != .silence && $0.reason != .lead }
            .sorted { $0.span.start < $1.span.start }
            .enumerated().map { ("c\($0.offset + 1)", $0.element) }
    }

    public static func buildPrompt(_ request: String, _ c: Context) -> String {
        let p = c.project, a = c.analysis, w = a.words
        let fps = p.media.first?.fps ?? 0
        // Transcript: index:word, cut words marked with ✂, a new line at each long pause.
        var lines: [String] = []
        var line = ""
        for (i, word) in w.enumerated() {
            if i > 0 && word.start - w[i - 1].end >= 0.6 && !line.isEmpty {
                lines.append(line); line = ""
            }
            if line.isEmpty { line = String(format: "(%@) ", formatTime(word.start)) }
            let kept = ProjectEditor.isKept(word, in: p.clips)
            line += "\(i):\(kept ? "" : "✂")\(word.text) "
            if line.count > 200 { lines.append(line); line = "" }
        }
        if !line.isEmpty { lines.append(line) }

        let cuts = namedCuts(p).map { item -> String in
            let range = ProjectEditor.words(in: item.r.span, a).map { "words \($0.lowerBound)–\($0.upperBound)" } ?? "no words"
            return "\(item.id): \(item.r.reason.label), \(range), \(String(format: "%.1fs", item.r.span.duration))\(item.r.note.isEmpty ? "" : " — \(item.r.note)")"
        }

        var starts: [Double] = []
        var t = 0.0
        for cl in p.clips { starts.append(t); t += cl.duration }
        var here = "Playhead: \(formatTime(c.playhead, fps: fps)) on the edit"
        if let loc = p.locate(c.playhead) {
            let src = loc.source
            if let wi = w.indices.min(by: { abs((w[$0].start + w[$0].end) / 2 - src) < abs((w[$1].start + w[$1].end) / 2 - src) }) {
                here += ", on word \(wi) “\(w[wi].text)”"
            }
        }
        var sel = "Nothing is selected."
        if let s = c.selection, s.upperBound < w.count {
            sel = "Selected words \(s.lowerBound)–\(s.upperBound): “\(w[s].map(\.text).joined(separator: " "))”"
        } else if let id = c.selectedClipID, let ci = p.clips.firstIndex(where: { $0.id == id }) {
            let cl = p.clips[ci]
            let r = ProjectEditor.words(in: TimeSpan(cl.srcIn, cl.srcOut), a)
            sel = "Selected clip \(ci + 1)" + (r.map { " (words \($0.lowerBound)–\($0.upperBound))" } ?? "")
        }

        let history = c.history.suffix(10).map { t -> String in
            var s = "\(t.role == "user" ? "EDITOR" : "YOU"): \(t.text)"
            if !t.applied.isEmpty { s += "\n  (changes made: \(t.applied.joined(separator: "; ")))" }
            if !t.suggested.isEmpty { s += "\n  (suggested, not applied: \(describe(t.suggested)))" }
            return s
        }

        let original = p.media.first?.duration ?? 0
        return """
        You are the assistant editor inside Bang On Editor, a video editing app. The editor (a person) is talking \
        to you in their own words, maybe typed fast, with typos, slang or speech-to-text mistakes. Work out what they \
        mean and do it. You edit by choosing which words of the take stay in the cut.

        THE TAKE (transcribed by Whisper, which mishears some words). Each word is index:word. A word marked ✂ is \
        currently cut out of the edit. (m:ss) is where the line starts in the raw footage.
        \(lines.joined(separator: "\n"))

        CURRENT EDIT: \(String(format: "%.1fs", p.duration)) of \(String(format: "%.1fs", original)) raw, \(p.clips.count) clips, pacing "\(p.pacing.rawValue)" \
        (natural keeps pauses up to 0.7s, tight 0.42s, punchy 0.28s).
        Cuts with a reason (pauses are not listed):
        \(cuts.isEmpty ? "none" : cuts.joined(separator: "\n"))
        \(here). \(sel)

        CONVERSATION SO FAR:
        \(history.isEmpty ? "(none)" : history.joined(separator: "\n"))

        EDITOR NOW SAYS: \(request)

        OPERATIONS you can use:
        - {"op":"remove_words","from":A,"to":B,"note":"why, few words"}: cut words A..B (inclusive).
        - {"op":"restore_words","from":A,"to":B}: bring words A..B back.
        - {"op":"restore_cut","id":"c3"}: bring back a listed cut.
        - {"op":"set_pacing","pacing":"natural|tight|punchy"}
        - {"op":"split","index":N}: split the clip just before word N.
        - {"op":"seek","index":N}: move the playhead to word N (for "go to", "show me", "where do I say").
        - {"op":"undo"}: undo the last change (for "undo that", "go back", "put it how it was").

        HOW TO DECIDE:
        - "this", "this bit", "here", "that line" mean the selection if there is one, otherwise the sentence at the playhead.
        - "that" / "it" in a follow-up usually means the thing the last change touched. To bring back what the last \
        change removed, restore those same words. Prefer exact word ranges from the conversation.
        - Cut whole phrases: start at the first word of the idea and end at its last word, so no sentence is left \
        dangling half-said. Remove the words that carry the idea the editor named, nothing more.
        - "Make it tighter/punchier/faster": set_pacing one step tighter, and if they want more, cut filler or repeated \
        points. "Slower / let it breathe": one step looser.
        - Questions about the edit ("what would make this better?", "is the opening strong?", "what should I cut?"): \
        use mode "suggest" — give a short honest opinion and put the edits you'd make in operations. They are NOT \
        applied until the editor says so. Do the same when the editor asks to preview or see options first.
        - If the editor says "do it", "yes", "go on", "apply that" after a suggestion, apply those suggested operations.
        - Ask ONE short question (mode "ask") when the thing they named matches more than one place in the take \
        (for example "the stat" when there are several stats, "the joke" when there are two) and the selection or \
        playhead doesn't settle it: offer each place as a short option (2–4 options, a few words each, quoting the \
        line). Never cut more than they named to dodge the choice. Also ask when the request could mean edits that are \
        really different and a wrong guess would cost them. Otherwise act, and state any assumption in the reply.
        - You can't yet do graphics, music, captions, colour, multicam or B-roll. If asked, say so plainly in one \
        sentence (mode "answer") and offer what you can do instead.
        - Use only word indices that exist above. Never invent text.

        REPLY with ONLY this JSON:
        {"mode":"apply|suggest|answer|ask","reply":"1–3 plain sentences to the editor, no jargon, no word numbers",\
        "operations":[...],"question":"only for ask","options":["only for ask"]}
        """
    }

    static func describe(_ ops: [Operation]) -> String {
        ops.map { o in
            switch o.op {
            case "remove_words", "restore_words": return "\(o.op) \(o.from ?? -1)–\(o.to ?? -1)"
            case "restore_cut": return "restore_cut \(o.id ?? "?")"
            case "set_pacing": return "set_pacing \(o.pacing ?? "?")"
            case "split", "seek": return "\(o.op) \(o.index ?? -1)"
            default: return o.op
            }
        }.joined(separator: ", ")
    }

    // MARK: Parse

    public static func parse(_ raw: String, provider: String) -> Answer? {
        guard let s = raw.firstIndex(of: "{"), let e = raw.lastIndex(of: "}") else { return nil }
        struct A: Decodable {
            var mode: String?
            var reply: String?
            var operations: [Operation]?
            var question: String?
            var options: [String]?
        }
        guard let a = try? JSONDecoder().decode(A.self, from: Data(raw[s...e].utf8)) else { return nil }
        let mode = ["apply", "suggest", "answer", "ask"].contains(a.mode ?? "") ? a.mode! : "apply"
        return Answer(reply: a.reply ?? "", mode: mode, operations: a.operations ?? [], question: a.question,
                      options: a.options ?? [], provider: provider)
    }

    // MARK: Apply

    /// Checks every operation against the take and applies the valid ones in order, as one change.
    public static func apply(_ ops: [Operation], to project: Project, analysis a: MediaAnalysis) -> Outcome {
        var p = project
        var applied: [String] = [], rejected: [String] = []
        var seek: Int?
        var undo = false
        let w = a.words
        let cuts = namedCuts(project)
        func quote(_ r: ClosedRange<Int>) -> String {
            let words = w[r].map(\.text)
            let text = words.count > 9 ? words.prefix(4).joined(separator: " ") + " … " + words.suffix(3).joined(separator: " ")
                                       : words.joined(separator: " ")
            return "“\(text)”"
        }
        func range(_ o: Operation) -> ClosedRange<Int>? {
            guard let f = o.from, let t = o.to ?? o.from, f >= 0, t < w.count, f <= t else { return nil }
            return f...t
        }
        for o in ops {
            let before = p.duration
            switch o.op {
            case "remove_words":
                guard let r = range(o) else { rejected.append("remove_words \(o.from ?? -1)–\(o.to ?? -1): not in the take"); continue }
                ProjectEditor.removeWords(&p, a, r, note: o.note.map { "\($0): \(quote(r))" })
                applied.append(String(format: "Cut %@ (words %d–%d, %.1fs)", quote(r), r.lowerBound, r.upperBound, before - p.duration))
            case "restore_words":
                guard let r = range(o) else { rejected.append("restore_words \(o.from ?? -1)–\(o.to ?? -1): not in the take"); continue }
                ProjectEditor.restoreWords(&p, a, r)
                applied.append(String(format: "Brought back %@ (words %d–%d, +%.1fs)", quote(r), r.lowerBound, r.upperBound, p.duration - before))
            case "restore_cut":
                guard let id = o.id, let c = cuts.first(where: { $0.id == id }) else { rejected.append("restore_cut \(o.id ?? "?"): no such cut"); continue }
                ProjectEditor.restoreSource(&p, a, c.r.span)
                let r = ProjectEditor.words(in: c.r.span, a)
                let what = c.r.reason == .manual ? "your earlier cut" : "the " + c.r.reason.label.lowercased()
                applied.append(String(format: "Brought back %@ %@(+%.1fs)", what,
                                      r.map { quote($0) + " (words \($0.lowerBound)–\($0.upperBound)) " } ?? "", p.duration - before))
            case "set_pacing":
                guard let pc = Pacing(rawValue: o.pacing ?? "") else { rejected.append("set_pacing \(o.pacing ?? "?"): unknown"); continue }
                guard pc != p.pacing else { continue }
                ProjectEditor.setPacing(&p, a, pc)
                applied.append(String(format: "Pacing set to %@ (%+.1fs)", pc.label, p.duration - before))
            case "split":
                guard let i = o.index, i > 0, i < w.count else { rejected.append("split \(o.index ?? -1): not in the take"); continue }
                let s = (w[i - 1].end + w[i].start) / 2
                guard ProjectEditor.isKept(w[i], in: p.clips) else { rejected.append("split \(i): that word is cut"); continue }
                ProjectEditor.split(&p, a, atSource: s)
                applied.append("Split before “\(w[i].text)” (word \(i))")
            case "seek":
                guard let i = o.index, i >= 0, i < w.count else { rejected.append("seek \(o.index ?? -1): not in the take"); continue }
                seek = i
            case "undo":
                undo = true
            default:
                rejected.append("\(o.op): not something I can do")
            }
        }
        var first: Double?
        if let o = ops.first(where: { ["remove_words", "restore_words"].contains($0.op) }), let r = range(o) { first = w[r.lowerBound].start }
        else if let o = ops.first(where: { $0.op == "restore_cut" }), let c = cuts.first(where: { $0.id == o.id }) { first = c.r.span.start }
        return Outcome(project: p, applied: applied, rejected: rejected, seekWord: seek, undo: undo, previewAt: first)
    }

    /// True if a change would take out more than half of what's left: too big to apply without a look first.
    public static func isDrastic(before: Project, after: Project) -> Bool {
        before.duration > 5 && after.duration < before.duration * 0.5
    }

    // MARK: Chat log on disk (shared by the app and the CLI)

    public static func loadHistory(projectDir: String) -> [Turn] {
        let path = (projectDir as NSString).appendingPathComponent("chat.json")
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let d = FileManager.default.contents(atPath: path), let h = try? dec.decode([Turn].self, from: d) else { return [] }
        return h
    }

    public static func saveHistory(_ h: [Turn], projectDir: String) {
        let path = (projectDir as NSString).appendingPathComponent("chat.json")
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]; enc.dateEncodingStrategy = .iso8601
        try? enc.encode(h).write(to: URL(fileURLWithPath: path))
    }
}
