import AppKit
import AVFoundation
import Combine
import CutEngine
import SwiftUI

/// The editor's state: the project, the player, selection, undo. Every edit is stored as a
/// decision on the source (removed / restored / split) and the cut is re-planned from those,
/// so pacing changes never throw away what the editor did by hand.
@MainActor
final class EditorStore: ObservableObject {
    @Published var project: Project?
    @Published var analyses: [String: MediaAnalysis] = [:]
    @Published var status = "Drop a clip here or press ⌘I to import"
    @Published var busy = false
    @Published var currentTime: Double = 0
    @Published var isPlaying = false
    @Published var selectedClipID: String?
    @Published var selectedWords: ClosedRange<Int>?
    @Published var zoom: Double = 40          // timeline pixels per second
    @Published var exportProgress: Float?
    @Published var errorMessage: String?
    /// Live clip layout while a trim is being dragged (nil when not trimming).
    @Published var trimPreview: [Clip]?
    /// The frame on screen before an edit, shown until the re-cut is ready (avoids a black flash).
    @Published var holdFrame: CGImage?
    private var holdToken = UUID()
    /// The conversation with the edit agent, saved as chat.json next to the project.
    @Published var chat: [EditAgent.Turn] = []
    @Published var chatBusy = false

    let player = AVPlayer()
    private var built: CompositionBuilder.Built?
    private var timeObserver: Any?
    private var undoStack: [Project] = []
    private var redoStack: [Project] = []
    private var keyMonitor: Any?
    private var shuttleRate: Float = 0
    var projectDir: String?

    var clips: [Clip] { trimPreview ?? project?.clips ?? [] }
    var duration: Double { clips.reduce(0) { $0 + $1.duration } }
    var primaryAsset: MediaAsset? { project?.media.first }
    var primaryAnalysis: MediaAnalysis? { primaryAsset.flatMap { analyses[$0.id] } }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var fps: Double { primaryAsset?.fps ?? 30 }
    var frame: Double { primaryAsset?.frameDuration ?? 1.0 / 30 }

    static var projectsRoot: String {
        if let saved = UserDefaults.standard.string(forKey: "projectsRoot") { return saved }
        let ssd = "/Volumes/PortableSSD"
        if FileManager.default.fileExists(atPath: ssd) { return ssd + "/BangOnEditor/Projects" }
        return FileManager.default.homeDirectoryForCurrentUser.path + "/Movies/Bang On Editor"
    }

    init() {
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.currentTime = t.seconds.isFinite ? t.seconds : 0
                self.isPlaying = self.player.rate != 0
            }
        }
        installKeys()
        if let last = UserDefaults.standard.string(forKey: "lastProject"), FileManager.default.fileExists(atPath: last) {
            openProject(at: last)
        }
    }

    // MARK: - Import and analysis

    func importClip(_ url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        let stamp = ISO8601DateFormatter().string(from: Date()).prefix(16).replacingOccurrences(of: ":", with: "-")
        let dir = (Self.projectsRoot as NSString).appendingPathComponent("\(name) \(stamp)")
        runAnalysis(path: url.path, dir: dir, name: name, pacing: project?.pacing ?? .tight)
    }

    private func runAnalysis(path: String, dir: String, name: String, pacing: Pacing) {
        busy = true
        errorMessage = nil
        status = "Starting…"
        player.pause()
        Task {
            let analyzer = Analyzer(projectDir: dir)
            analyzer.progress = { stage in Task { @MainActor in self.status = stage.rawValue + "…" } }
            let started = Date()
            do {
                let out = try await analyzer.analyze(path: path, pacing: pacing)
                var p = Project(name: name, media: [out.asset], clips: out.plan.clips, removed: out.plan.removed, pacing: pacing)
                p.findings[out.asset.id] = out.flubs.findings
                p.aiProvider = out.flubs.provider
                p.aiError = out.flubs.aiError
                self.projectDir = dir
                self.analyses = [out.asset.id: out.analysis]
                self.project = p
                self.undoStack = []; self.redoStack = []
                self.selectedClipID = nil; self.selectedWords = nil
                self.chat = EditAgent.loadHistory(projectDir: dir)
                self.save()
                await self.rebuildPlayer(keepTime: 0)
                let secs = Date().timeIntervalSince(started)
                let removedSecs = out.asset.duration - p.duration
                self.status = String(format: "Cut %@ down to %@ (%d edits, %.1fs removed) in %.0fs. %@",
                                     formatTime(out.asset.duration), formatTime(p.duration), max(0, p.clips.count - 1),
                                     removedSecs, secs, self.aiSummary)
            } catch {
                self.errorMessage = error.localizedDescription
                self.status = "Import failed"
            }
            self.busy = false
        }
    }

    var aiSummary: String {
        guard let p = project else { return "" }
        if let prov = p.aiProvider { return "Flubs read by \(prov == "claude" ? "Claude" : "Codex")." }
        return "AI unavailable (\(p.aiError ?? "no provider")) — only repeated lines were checked."
    }

    // MARK: - Save / open

    func save() {
        guard var p = project, let dir = projectDir else { return }
        p.updatedAt = Date()
        project = p
        let path = (dir as NSString).appendingPathComponent("project.json")
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try enc.encode(p).write(to: URL(fileURLWithPath: path))
            UserDefaults.standard.set(path, forKey: "lastProject")
        } catch { errorMessage = "Could not save: \(error.localizedDescription)" }
    }

    func openProject(at path: String) {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let d = FileManager.default.contents(atPath: path), let p = try? dec.decode(Project.self, from: d) else {
            errorMessage = "Could not open \(path)"; return
        }
        let dir = (path as NSString).deletingLastPathComponent
        let analyzer = Analyzer(projectDir: dir)
        var a: [String: MediaAnalysis] = [:]
        for m in p.media { if let x = analyzer.loadAnalysis(m) { a[m.id] = x } }
        projectDir = dir
        analyses = a
        project = p
        undoStack = []; redoStack = []
        chat = EditAgent.loadHistory(projectDir: dir)
        status = "Opened \(p.name). \(aiSummary)"
        Task { await rebuildPlayer(keepTime: 0) }
    }

    // MARK: - Player

    func rebuildPlayer(keepTime: Double? = nil) async {
        guard let p = project, !p.clips.isEmpty else { player.replaceCurrentItem(with: nil); return }
        let t = keepTime ?? currentTime
        if let old = built {
            let gen = AVAssetImageGenerator(asset: old.composition)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 1920, height: 1080)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            if let img = try? await gen.image(at: CMTime(seconds: currentTime, preferredTimescale: 60000)).image { holdFrame = img }
        }
        do {
            let b = try await CompositionBuilder.build(p)
            built = b
            let item = AVPlayerItem(asset: b.composition)
            item.audioMix = b.audioMix
            player.replaceCurrentItem(with: item)
            seek(min(t, max(0, p.duration - frame)))
            // The layer reports the new frame and clears the held one; this is only a backstop.
            let token = UUID()
            holdToken = token
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                if self?.holdToken == token { self?.holdFrame = nil }
            }
        } catch { errorMessage = "Playback: \(error.localizedDescription)" }
    }

    func seek(_ t: Double) {
        let clamped = max(0, min(t, max(0, duration - frame / 2)))
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func togglePlay() {
        if player.rate != 0 { player.pause(); shuttleRate = 0 }
        else {
            if currentTime >= duration - frame { seek(0) }
            player.play()
        }
    }

    func step(frames n: Int) { player.pause(); seek((currentTime / frame).rounded() * frame + Double(n) * frame) }

    /// J / K / L shuttle: each press of L or J doubles the speed in that direction.
    func shuttle(_ dir: Int) {
        if dir == 0 { player.pause(); shuttleRate = 0; return }
        if (dir > 0 && shuttleRate > 0) || (dir < 0 && shuttleRate < 0) { shuttleRate = min(8, abs(shuttleRate) * 2) * Float(dir) }
        else { shuttleRate = Float(dir) }
        player.rate = shuttleRate
    }

    /// Timeline times of every edit point.
    var editPoints: [Double] {
        var t = 0.0
        return [0] + clips.map { t += $0.duration; return t }
    }

    func jumpToEdit(_ dir: Int) {
        let pts = editPoints
        let target = dir > 0 ? pts.first { $0 > currentTime + frame / 2 } : pts.last { $0 < currentTime - frame / 2 }
        if let target { player.pause(); seek(target) }
    }

    // MARK: - Editing (every edit is undoable)

    private func checkpoint() {
        guard let p = project else { return }
        undoStack.append(p)
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    func undo() {
        guard let prev = undoStack.popLast(), let cur = project else { return }
        redoStack.append(cur)
        project = prev
        afterEdit("Undone")
    }

    func redo() {
        guard let next = redoStack.popLast(), let cur = project else { return }
        undoStack.append(cur)
        project = next
        afterEdit("Redone")
    }

    private func afterEdit(_ message: String) {
        save()
        status = message
        Task { await rebuildPlayer() }
    }

    /// Runs an edit from the engine on the current project (no undo step of its own).
    private func edit(_ f: (inout Project, MediaAnalysis) -> Void) {
        guard var p = project, let a = primaryAnalysis else { return }
        f(&p, a)
        project = p
    }

    func setPacing(_ pacing: Pacing) {
        guard project != nil, project?.pacing != pacing else { return }
        checkpoint()
        edit { ProjectEditor.setPacing(&$0, $1, pacing) }
        afterEdit("Pacing: \(pacing.label). Now \(formatTime(duration)).")
    }

    /// Takes a source range out of the edit.
    func removeSource(_ span: TimeSpan, note: String) {
        checkpoint()
        edit { ProjectEditor.removeSource(&$0, $1, span, note: note) }
        afterEdit("Removed \(String(format: "%.2fs", span.duration)). ⌘Z to undo.")
    }

    /// Brings a source range back into the edit.
    func restoreSource(_ span: TimeSpan, message: String = "Restored") {
        checkpoint()
        edit { ProjectEditor.restoreSource(&$0, $1, span) }
        afterEdit("\(message). ⌘Z to undo.")
    }

    func restore(_ r: RemovedRange) { restoreSource(r.span, message: "Restored “\(r.reason.label)”") }

    func deleteSelectedClip() {
        guard let id = selectedClipID, let c = clips.first(where: { $0.id == id }) else { return }
        selectedClipID = nil
        removeSource(TimeSpan(c.srcIn, c.srcOut), note: "Clip deleted on the timeline")
    }

    func splitAtPlayhead() {
        guard let p = project, let loc = p.locate(currentTime) else { return }
        let c = p.clips[loc.index]
        guard loc.source > c.srcIn + frame, loc.source < c.srcOut - frame else { status = "Too close to an edit to split"; return }
        checkpoint()
        edit { ProjectEditor.split(&$0, $1, atSource: loc.source) }
        afterEdit("Split at \(formatTime(currentTime, fps: fps))")
    }

    // Trimming: live preview while dragging, committed as a source decision on release.
    func trimPreview(clipID: String, leftEdge: Bool, delta: Double) {
        guard let base = project?.clips, let i = base.firstIndex(where: { $0.id == clipID }), let asset = primaryAsset else { return }
        var cl = base
        var c = cl[i]
        let d = (delta / frame).rounded() * frame
        if leftEdge {
            let lower = i > 0 && cl[i - 1].assetId == c.assetId ? max(0, cl[i - 1].srcOut) : 0
            c.srcIn = min(max(lower, c.srcIn + d), c.srcOut - frame)
        } else {
            let upper = i + 1 < cl.count && cl[i + 1].assetId == c.assetId ? cl[i + 1].srcIn : asset.duration
            c.srcOut = max(min(upper, c.srcOut + d), c.srcIn + frame)
        }
        cl[i] = c
        trimPreview = cl
    }

    func commitTrim(clipID: String) {
        guard let preview = trimPreview, let old = project?.clips.first(where: { $0.id == clipID }),
              let new = preview.first(where: { $0.id == clipID }) else { trimPreview = nil; return }
        trimPreview = nil
        if new.srcIn > old.srcIn + 1e-6 { removeSource(TimeSpan(old.srcIn, new.srcIn), note: "Trimmed head") }
        else if new.srcIn < old.srcIn - 1e-6 { restoreSource(TimeSpan(new.srcIn, old.srcIn), message: "Extended head") }
        if new.srcOut < old.srcOut - 1e-6 { removeSource(TimeSpan(new.srcOut, old.srcOut), note: "Trimmed tail") }
        else if new.srcOut > old.srcOut + 1e-6 { restoreSource(TimeSpan(old.srcOut, new.srcOut), message: "Extended tail") }
    }

    // Transcript edits.
    func removeSelectedWords() {
        guard let sel = selectedWords, let a = primaryAnalysis, let asset = primaryAsset else { return }
        let text = a.words[sel].map(\.text).joined(separator: " ")
        selectedWords = nil
        removeSource(ProjectEditor.removalSpan(a, sel, assetDuration: asset.duration, pacing: project?.pacing ?? .tight), note: "“\(text)”")
    }

    func restoreSelectedWords() {
        guard let sel = selectedWords, let a = primaryAnalysis, let asset = primaryAsset else { return }
        selectedWords = nil
        restoreSource(ProjectEditor.restoreSpan(a, sel, assetDuration: asset.duration, pacing: project?.pacing ?? .tight), message: "Restored words")
    }

    func isKept(_ word: Word) -> Bool { ProjectEditor.isKept(word, in: clips) }

    func timelineTime(ofSource s: Double) -> Double? {
        guard let asset = primaryAsset else { return nil }
        var t = 0.0
        for c in clips {
            if c.assetId == asset.id && s >= c.srcIn && s < c.srcOut { return t + (s - c.srcIn) }
            t += c.duration
        }
        return nil
    }

    /// Where a removed source range sits in the edit: the edit point it was cut out at.
    func editPoint(forRemoved r: RemovedRange) -> Double {
        var t = 0.0
        for c in clips { if c.srcIn >= r.span.end - 1e-3 { return t }; t += c.duration }
        return t
    }

    // MARK: - Plain-English editing

    /// Sends what the editor typed to the edit agent. The answer is applied as one undoable change,
    /// offered as a suggestion, answered, or turned into one short question.
    func sendChat(_ text: String) {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !chatBusy, let p = project, let a = primaryAnalysis else { return }
        let ctx = EditAgent.Context(project: p, analysis: a, playhead: currentTime, selection: selectedWords,
                                    selectedClipID: selectedClipID, history: chat)
        chat.append(EditAgent.Turn(role: "user", text: request))
        saveChat()
        chatBusy = true
        status = "Thinking about “\(request)”…"
        let started = Date()
        Task.detached(priority: .userInitiated) {
            let result = Result { try EditAgent.ask(request, context: ctx) }
            await MainActor.run {
                self.chatBusy = false
                switch result {
                case .failure(let e):
                    var t = EditAgent.Turn(role: "editor", text: "I couldn't reach the AI: \(e.localizedDescription)")
                    t.failed = true
                    self.chat.append(t)
                    self.status = "AI unavailable"
                case .success(let ans):
                    self.handle(ans, basedOn: p)
                    self.status = String(format: "Answered in %.0fs", Date().timeIntervalSince(started))
                }
                self.saveChat()
            }
        }
    }

    private func handle(_ ans: EditAgent.Answer, basedOn asked: Project) {
        var turn = EditAgent.Turn(role: "editor", text: ans.reply)
        turn.mode = ans.mode
        switch ans.mode {
        case "apply":
            // The editor may have changed the cut while the AI was thinking: apply to what's there now.
            guard let a = primaryAnalysis, let cur = project else { break }
            let out = EditAgent.apply(ans.operations, to: cur, analysis: a)
            if out.undo {
                if canUndo { undo(); turn.applied = ["Undid the last change"] } else { turn.text += " (There's nothing to undo.)" }
            } else if EditAgent.isDrastic(before: cur, after: out.project) {
                setSuggestion(ans.operations, on: &turn)
                turn.text += " That would cut more than half the edit, so I haven't done it yet. Press Apply if you're sure."
            } else if !out.applied.isEmpty {
                commit(out, into: &turn)
            }
            if let wi = out.seekWord, let w = primaryAnalysis?.words[wi] {
                player.pause()
                seek(timelineTime(ofSource: w.start + 0.001) ?? playPoint(forSource: w.start))
            }
            if !out.rejected.isEmpty { turn.text += " (Skipped: \(out.rejected.joined(separator: "; ")))" }
        case "suggest":
            setSuggestion(ans.operations, on: &turn)
        case "ask":
            turn.question = ans.question
            turn.options = ans.options
        default: break
        }
        chat.append(turn)
    }

    /// Applies an outcome as ONE undo step and shows where it landed.
    private func commit(_ out: EditAgent.Outcome, into turn: inout EditAgent.Turn) {
        checkpoint()
        project = out.project
        turn.applied = out.applied
        turn.previewAt = out.previewAt
        afterEdit(out.applied.count == 1 ? out.applied[0] + ". ⌘Z to undo." : "\(out.applied.count) changes. ⌘Z undoes them all.")
        if let s = out.previewAt { player.pause(); seek(max(0, playPoint(forSource: s) - 2)) }
    }

    private func setSuggestion(_ ops: [EditAgent.Operation], on turn: inout EditAgent.Turn) {
        guard let p = project, let a = primaryAnalysis else { return }
        let preview = EditAgent.apply(ops, to: p, analysis: a)
        guard !preview.applied.isEmpty else { return }
        turn.suggested = ops
        turn.suggestedPreview = preview.applied
        turn.suggestedDuration = preview.project.duration
    }

    /// The latest suggestion, if nothing has changed the edit since (only that one can be applied).
    var applicableSuggestionID: String? {
        guard let i = chat.lastIndex(where: { !$0.suggested.isEmpty }) else { return nil }
        let laterChange = chat[(i + 1)...].contains { !$0.applied.isEmpty }
        return laterChange ? nil : chat[i].id
    }

    /// Applies a suggestion the editor accepted.
    func applySuggestion(_ turnID: String) {
        guard let i = chat.firstIndex(where: { $0.id == turnID }), let a = primaryAnalysis, let cur = project else { return }
        let out = EditAgent.apply(chat[i].suggested, to: cur, analysis: a)
        chat[i].suggested = []
        var turn = EditAgent.Turn(role: "editor", text: out.applied.isEmpty ? "Nothing to change — that's already how the edit is." : "Done.")
        if !out.applied.isEmpty { commit(out, into: &turn) }
        chat.append(turn)
        saveChat()
    }

    func undoFromChat() {
        guard canUndo else { return }
        undo()
        var t = EditAgent.Turn(role: "editor", text: "Undone.")
        t.applied = ["Undid the last change"]
        chat.append(t)
        saveChat()
    }

    /// Plays from just before a change so the editor can hear the join.
    func preview(_ turn: EditAgent.Turn) {
        guard let s = turn.previewAt else { return }
        seek(max(0, playPoint(forSource: s) - 2))
        player.play()
    }

    func clearChat() { chat = []; saveChat() }

    private func saveChat() {
        guard let dir = projectDir else { return }
        EditAgent.saveHistory(chat, projectDir: dir)
    }

    /// Timeline time where a source moment is, or where it would be (the edit point it was cut at).
    func playPoint(forSource s: Double) -> Double {
        var t = 0.0
        for c in clips {
            if s < c.srcOut { return t + max(0, s - c.srcIn) }
            t += c.duration
        }
        return t
    }

    // MARK: - Export

    func exportMovie(_ preset: Exporter.Preset) {
        guard let p = project else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(p.name) edit.mov"
        panel.allowedContentTypes = [.quickTimeMovie]
        if let dir = projectDir { panel.directoryURL = URL(fileURLWithPath: dir) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exportProgress = 0
        status = "Exporting \(preset.label)…"
        let started = Date()
        Task {
            do {
                try await Exporter.exportMovie(p, to: url.path, preset: preset) { f in
                    Task { @MainActor in self.exportProgress = f }
                }
                status = String(format: "Exported %@ in %.0fs", url.lastPathComponent, Date().timeIntervalSince(started))
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { errorMessage = error.localizedDescription; status = "Export failed" }
            exportProgress = nil
        }
    }

    func exportTimeline() {
        guard let p = project else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(p.name).otio"
        if let dir = projectDir { panel.directoryURL = URL(fileURLWithPath: dir) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Exporter.writeOTIO(p, to: url.path)
            status = "Timeline saved for Resolve / Premiere: \(url.lastPathComponent)"
        } catch { errorMessage = error.localizedDescription }
    }

    /// A project file opens; anything else is imported as a clip.
    func open(_ url: URL) {
        if url.pathExtension.lowercased() == "json" { openProject(at: url.path) } else { importClip(url) }
    }

    func chooseImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importClip(url)
    }

    func chooseOpen() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.directoryURL = URL(fileURLWithPath: Self.projectsRoot)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openProject(at: url.path)
    }

    // MARK: - Keyboard

    private func installKeys() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            // Leave typing in text fields alone.
            if let r = NSApp.keyWindow?.firstResponder, r is NSTextView { return e }
            let mods = e.modifierFlags.intersection([.command, .option, .control])
            if !mods.isEmpty { return e }
            let shift = e.modifierFlags.contains(.shift)
            switch e.keyCode {
            case 49: togglePlay(); return nil                                   // space
            case 123: shift ? seek(currentTime - 1) : step(frames: -1); return nil // ←
            case 124: shift ? seek(currentTime + 1) : step(frames: 1); return nil  // →
            case 126: jumpToEdit(-1); return nil                                // ↑
            case 125: jumpToEdit(1); return nil                                 // ↓
            case 51, 117:                                                       // delete
                if selectedWords != nil { removeSelectedWords() } else { deleteSelectedClip() }
                return nil
            default: break
            }
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "j": shuttle(-1); return nil
            case "k": shuttle(0); return nil
            case "l": shuttle(1); return nil
            case "s", "b": splitAtPlayhead(); return nil
            case "=", "+": zoom = min(800, zoom * 1.5); return nil
            case "-": zoom = max(4, zoom / 1.5); return nil
            default: return e
            }
        }
    }
}
