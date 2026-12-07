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
    @Published var selectedOverlayID: String?
    /// Pending preview rebuild while an Effect Controls value is dragged.
    var controlsRebuild: Task<Void, Never>?
    @Published var selectedGraphicID: String?
    @Published var showNewGraphic = false
    @Published var showCaptions = false
    @Published var showVersions = false
    @Published var showColor = false
    /// Plain subtitle cues for the preview (the export burns in the same ones).
    @Published var subtitleCues: [Captions.Cue] = []
    /// Graphics are played live from their files (instant changes); off = play their renders.
    @Published var liveGraphics = UserDefaults.standard.object(forKey: "liveGraphics") as? Bool ?? true {
        didSet { UserDefaults.standard.set(liveGraphics, forKey: "liveGraphics"); Task { await rebuildPlayer() } }
    }
    /// Play big footage from light proxies (export always uses the originals).
    @Published var useProxies = UserDefaults.standard.object(forKey: "useProxies") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useProxies, forKey: "useProxies"); Task { await rebuildPlayer() } }
    }
    @Published var proxyStatus: String?
    @Published var selectedSoundID: String?
    /// Graphics whose words changed under them since they were designed.
    @Published var staleGraphics: Set<String> = []
    @Published var selectedWords: ClosedRange<Int>?
    @Published var zoom: Double = 40          // timeline pixels per second
    /// Premiere-style tools and marks.
    @Published var tool: EditTool = .select
    @Published var snapping = true
    @Published var markIn: Double?
    @Published var markOut: Double?
    var clipboard: TimelineClipboard?
    var timelineWidth: CGFloat = 1000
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
    /// The picture's size (what the overlays are laid out against).
    var renderSize: CGSize { built?.renderSize ?? project?.graphicSize ?? CGSize(width: 1920, height: 1080) }
    private var timeObserver: Any?
    private var undoStack: [Project] = []
    private var redoStack: [Project] = []
    private var keyMonitor: Any?
    private var shuttleRate: Float = 0
    var projectDir: String?

    var clips: [Clip] { trimPreview ?? project?.clips ?? [] }
    var duration: Double { clips.reduce(0) { $0 + $1.duration } }
    /// The clip that sets the edit's frame rate and size: the first in story order.
    var primaryAsset: MediaAsset? { project?.storyOrder.first ?? project?.media.first }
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
        // Opens on the start screen: the last project is the first of the recent ones, one click away.
        refreshRecents()
    }

    // MARK: - Projects: recent, open, close

    struct RecentProject: Identifiable, Equatable {
        var id: String { path }
        let path: String, name: String, folder: String, modified: Date
    }
    @Published var recents: [RecentProject] = []

    /// The project file of a folder or file the editor picked or dropped (a project folder, or its .json).
    static func projectFile(in url: URL) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue { return url.pathExtension.lowercased() == "json" ? url.path : nil }
        let f = url.appendingPathComponent("project.json").path
        return FileManager.default.fileExists(atPath: f) ? f : nil
    }

    /// Projects in the projects folder and any opened from elsewhere, newest first.
    func refreshRecents() {
        let root = Self.projectsRoot
        let remembered = UserDefaults.standard.stringArray(forKey: "recentProjects") ?? []
        let hidden = Set(UserDefaults.standard.stringArray(forKey: "hiddenProjects") ?? [])
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            var paths = remembered
            for d in (try? fm.contentsOfDirectory(atPath: root)) ?? [] where !d.hasPrefix(".") { paths.append(root + "/" + d + "/project.json") }
            var seen = Set<String>(), out: [RecentProject] = []
            for p in paths where !seen.contains(p) && !hidden.contains(p) {
                seen.insert(p)
                guard let mod = (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date else { continue }
                let folder = (p as NSString).deletingLastPathComponent
                // The project's own name, else the folder's without the date stamp it was made with.
                var name = (folder as NSString).lastPathComponent
                if let r = name.range(of: #" \d{4}-\d{2}-\d{2}T\d{2}-\d{2}$"#, options: .regularExpression) { name.removeSubrange(r) }
                if let h = FileHandle(forReadingAtPath: p) {
                    let head = String(decoding: h.readData(ofLength: 4096), as: UTF8.self); try? h.close()
                    if let r = head.range(of: #""name"\s*:\s*"([^"]*)""#, options: .regularExpression) {
                        let m = String(head[r]); if let q = m.dropLast().lastIndex(of: "\"") { let n = String(m[m.index(after: q)...].dropLast()); if !n.isEmpty { name = n } }
                    }
                }
                out.append(RecentProject(path: p, name: name, folder: (folder as NSString).abbreviatingWithTildeInPath, modified: mod))
            }
            out.sort { $0.modified > $1.modified }
            let list = Array(out.prefix(40))
            await MainActor.run { self.recents = list }
        }
    }

    func rememberRecent(_ path: String) {
        var list = UserDefaults.standard.stringArray(forKey: "recentProjects") ?? []
        list.removeAll { $0 == path }; list.insert(path, at: 0)
        UserDefaults.standard.set(Array(list.prefix(30)), forKey: "recentProjects")
        var hidden = UserDefaults.standard.stringArray(forKey: "hiddenProjects") ?? []
        hidden.removeAll { $0 == path }
        UserDefaults.standard.set(hidden, forKey: "hiddenProjects")
    }

    /// Takes a project off the list (the files stay where they are).
    func forgetRecent(_ path: String) {
        var hidden = UserDefaults.standard.stringArray(forKey: "hiddenProjects") ?? []
        hidden.append(path)
        UserDefaults.standard.set(hidden, forKey: "hiddenProjects")
        var list = UserDefaults.standard.stringArray(forKey: "recentProjects") ?? []
        list.removeAll { $0 == path }
        UserDefaults.standard.set(list, forKey: "recentProjects")
        recents.removeAll { $0.path == path }
    }

    /// Back to the start screen. Every change is already saved.
    func closeProject() {
        guard project != nil, !busy else { return }
        player.pause()
        player.replaceCurrentItem(with: nil)
        built = nil
        project = nil; projectDir = nil; projectFile = nil
        analyses = [:]; undoStack = []; redoStack = []
        selectedClipID = nil; selectedWords = nil; selectedOverlayID = nil
        chat = []
        status = ""
        refreshRecents()
    }

    // MARK: - Import and analysis

    /// Starts a new project from one or more clips.
    func importClips(_ urls: [URL]) {
        guard let first = urls.first else { return }
        let name = urls.count == 1 ? first.deletingPathExtension().lastPathComponent : first.deletingLastPathComponent().lastPathComponent
        let stamp = ISO8601DateFormatter().string(from: Date()).prefix(16).replacingOccurrences(of: ":", with: "-")
        let dir = (Self.projectsRoot as NSString).appendingPathComponent("\(name) \(stamp)")
        projectFile = nil
        projectDir = dir
        project = nil
        analyses = [:]
        undoStack = []; redoStack = []
        selectedClipID = nil; selectedWords = nil
        chat = []
        analyse(urls, into: dir, name: name)
    }

    func importClip(_ url: URL) { importClips([url]) }

    /// Adds clips to the open project (or starts one).
    func addClips(_ urls: [URL]) {
        guard project != nil, let dir = projectDir else { importClips(urls); return }
        let known = Set(project!.media.map(\.path))
        let fresh = urls.filter { !known.contains($0.path) }
        guard !fresh.isEmpty else { status = "Those clips are already in the project"; return }
        analyse(fresh, into: dir, name: project!.name)
    }

    /// Analyses clips one after another; each joins the edit as soon as it's ready.
    private func analyse(_ urls: [URL], into dir: String, name: String) {
        busy = true
        errorMessage = nil
        player.pause()
        let pacing = project?.pacing ?? .tight
        Task {
            let analyzer = Analyzer(projectDir: dir)
            let started = Date()
            var failed: [String] = []
            // 1. Measure every new clip's sound (quick).
            var fresh: [String] = []
            if let p = self.project, let dir = self.projectDir { ProjectFiles.snapshot(p, path: self.projectFile ?? dir + "/project.json", force: true) }
            // Several clips at once (sound measuring is light); results join in the order they were chosen.
            var measured = 0
            let results: [(Int, Result<Analyzer.Output, Error>)] = await withTaskGroup(of: (Int, Result<Analyzer.Output, Error>).self) { group in
                var it = urls.enumerated().makeIterator()
                func next() {
                    guard let (k, url) = it.next() else { return }
                    group.addTask {
                        let a = Analyzer(projectDir: dir)
                        do { return (k, .success(try await a.analyze(path: url.path, pacing: pacing, transcribe: false))) }
                        catch { return (k, .failure(error)) }
                    }
                }
                for _ in 0..<4 { next() }
                var out: [(Int, Result<Analyzer.Output, Error>)] = []
                for await r in group {
                    out.append(r); measured += 1
                    self.status = "Measuring the sound: \(measured) of \(urls.count) clips…"
                    next()
                }
                return out.sorted { $0.0 < $1.0 }
            }
            for (k, r) in results {
                switch r {
                case .success(let out):
                    var p = self.project ?? Project(name: name, media: [], clips: [], removed: [], pacing: pacing)
                    if !p.media.contains(where: { $0.id == out.asset.id }) { p.media.append(out.asset) }
                    self.analyses[out.asset.id] = out.analysis
                    self.project = p
                    fresh.append(out.asset.id)
                case .failure(let e): failed.append("\(urls[k].lastPathComponent): \(e.localizedDescription)")
                }
            }
            // 2. Cameras that filmed the same moment become one multicam (synced by their sound).
            if var p = self.project, p.media.count > 1 {
                self.status = "Syncing cameras by their sound…"
                let media = p.media, an = self.analyses
                let found = await Task.detached { Multicam.findGroups(media, an, wav: { analyzer.samples($0) }) }.value
                p.multicam = Multicam.merge(found, into: p.multicam)
                self.project = p
            }
            // 3. Transcribe what the edit is cut from (not the extra angles); each clip joins the edit when done.
            let todo = (self.project?.media ?? []).filter { m in
                self.project?.group(of: m.id).map { $0.audio == m.id } ?? true
            }.filter { self.analyses[$0.id]?.transcribed == false || fresh.contains($0.id) }
            // Two transcriptions at once (Whisper is heavy); each clip joins the edit as soon as it's done.
            var heard = 0
            let stream = AsyncStream<(MediaAsset, Result<Analyzer.Output, Error>)> { cont in
                Task.detached {
                    await withTaskGroup(of: Void.self) { group in
                        var it = todo.makeIterator()
                        func next() {
                            guard let m = it.next() else { return }
                            group.addTask {
                                let a = Analyzer(projectDir: dir)
                                do { cont.yield((m, .success(try await a.analyze(path: m.path, pacing: pacing, transcribe: true)))) }
                                catch { cont.yield((m, .failure(error))) }
                            }
                        }
                        next(); next()
                        for await _ in group { next() }
                    }
                    cont.finish()
                }
            }
            if !todo.isEmpty { self.status = "Transcribing \(todo.count) clip\(todo.count == 1 ? "" : "s"), two at a time…" }
            for await (m, result) in stream {
                heard += 1
                if todo.count > 1 { self.status = "Transcribed \(heard) of \(todo.count) clips (\(m.fileName))…" }
                do {
                    let out = try result.get()
                    guard var p = self.project else { break }
                    p.findings[m.id] = out.flubs.findings
                    p.aiProvider = out.flubs.provider ?? p.aiProvider
                    p.aiError = out.flubs.aiError
                    self.analyses[m.id] = out.analysis
                    p.order = ProjectEditor.defaultOrder(p.media)
                    let wasOut = p.excluded
                    p.excluded = Set(MediaCheck.mismatched(p.media, order: p.order).map(\.id))
                        .union(wasOut.filter { id in p.media.contains { $0.id == id } && id != m.id })
                    ProjectEditor.matchTakes(&p, self.analyses)
                    self.project = p
                    self.save()
                    await self.rebuildPlayer(keepTime: self.currentTime)
                } catch {
                    failed.append("\(m.fileName): \(error.localizedDescription)")
                }
            }
            // 3b. A-roll and B-roll: new clips with (almost) no speech are pictures to cut to, not story.
            if var p = self.project {
                let grouped = Set(p.multicam.flatMap { $0.angles.map(\.assetId) })
                let pics = p.media.filter { m in fresh.contains(m.id) && !m.isAudioOnly && !grouped.contains(m.id) && !p.broll.contains(m.id)
                    && BrollNotes.looksLikeBroll(duration: m.duration, words: self.analyses[m.id]?.words.count ?? 0) }
                // Never all of them: a shoot needs someone talking.
                if !pics.isEmpty && pics.count < p.media.filter({ !p.broll.contains($0.id) }).count {
                    for m in pics { p.broll.insert(m.id) }
                    ProjectEditor.matchTakes(&p, self.analyses)
                    self.project = p
                    self.save()
                    await self.rebuildPlayer(keepTime: self.currentTime)
                }
                let undescribed = p.media.filter { p.broll.contains($0.id) && p.brollNotes[$0.id] == nil }
                if !undescribed.isEmpty {
                    let notes = await Task.detached {
                        BrollNotes.describe(undescribed, projectDir: dir) { msg in Task { @MainActor in self.status = msg + "…" } }
                    }.value
                    if var q = self.project { for (k, v) in notes { q.brollNotes[k] = v }; self.project = q; self.save() }
                }
            }
            // 4. Multicam: read the faces in each angle and cut to whoever is speaking.
            if var p = self.project, !p.multicam.isEmpty {
                let an = self.analyses
                p = await Task.detached {
                    var q = p
                    Multicam.prepare(&q, an, analyzer: analyzer) { msg in Task { @MainActor in self.status = msg + "…" } }
                    return q
                }.value
                ProjectEditor.replan(&p, an)
                self.project = p
                self.save()
                await self.rebuildPlayer(keepTime: self.currentTime)
            }
            self.busy = false
            self.makeProxies()
            guard let p = self.project else {
                self.errorMessage = failed.joined(separator: "\n"); self.status = "Import failed"; return
            }
            let raw = p.storyOrder.reduce(0) { $0 + $1.duration }
            var msg = String(format: "%@ → %@ from %d clip%@ in %.0fs.", formatTime(raw), formatTime(p.duration),
                             p.storyOrder.count, p.storyOrder.count == 1 ? "" : "s", Date().timeIntervalSince(started))
            if !p.takeGroups.isEmpty { msg += " \(p.takeGroups.count) line\(p.takeGroups.count == 1 ? "" : "s") had more than one take." }
            if !p.excluded.isEmpty { msg += " \(p.excluded.count) clip\(p.excluded.count == 1 ? "" : "s") left out (see Clips)." }
            if !p.broll.isEmpty { msg += " \(p.broll.count) B-roll clip\(p.broll.count == 1 ? "" : "s") ready for the AI (Auto-Edit places them)." }
            for g in p.multicam { msg += " Multicam: \(g.angles.count) cameras synced, \(Set(p.clips.compactMap(\.video)).count + 1) angles used." }
            self.status = msg + " " + self.aiSummary
            if !failed.isEmpty { self.errorMessage = "Couldn't import:\n" + failed.joined(separator: "\n") }
        }
    }

    var aiSummary: String {
        guard let p = project else { return "" }
        if let prov = p.aiProvider { return "Flubs read by \(prov == "claude" ? "Claude" : "Codex")." }
        // No error recorded: the flub read just never ran on this project (made from the command line), not a broken AI.
        guard let e = p.aiError else { return "" }
        return "AI flub check failed (\(e)) — only repeated lines were checked."
    }

    // MARK: - Save / open

    func save() {
        guard var p = project, let dir = projectDir else { return }
        p.updatedAt = Date()
        project = p
        // Save back to the file that was opened (not always project.json).
        let path = projectFile ?? (dir as NSString).appendingPathComponent("project.json")
        do {
            // Atomic: a crash mid-save keeps the last good file. A version every couple of minutes, undo kept on disk.
            try ProjectFiles.save(p, to: path)
            UserDefaults.standard.set(path, forKey: "lastProject")
            if recents.first?.path != path { rememberRecent(path) }
            if ProjectFiles.snapshot(p, path: path) != nil { ProjectFiles.saveUndo(undoStack, path: path) }
        } catch { errorMessage = "Could not save: \(error.localizedDescription)" }
    }
    /// The project file in use; nil for a new import (saved as project.json in its folder).
    var projectFile: String?

    func openProject(at path: String) {
        guard let p = try? ProjectFiles.load(path) else {
            // A damaged file: offer the newest version that still reads.
            if let v = ProjectFiles.versions(path).first(where: { (try? ProjectFiles.load($0.path)) != nil }) {
                errorMessage = "\((path as NSString).lastPathComponent) couldn't be read; opened the version from \(v.date.formatted()) instead."
                openProject(at: v.path); projectFile = path; return
            }
            errorMessage = "Could not open \(path)"; return
        }
        let dir = (path as NSString).deletingLastPathComponent
        let analyzer = Analyzer(projectDir: dir)
        var a: [String: MediaAnalysis] = [:]
        for m in p.media { if let x = analyzer.loadAnalysis(m) { a[m.id] = x } }
        projectDir = dir
        projectFile = path
        rememberRecent(path)
        analyses = a
        project = p
        undoStack = ProjectFiles.loadUndo(path: path); redoStack = []
        chat = EditAgent.loadHistory(projectDir: dir)
        DispatchQueue.main.async { self.makeProxies() }
        // Older graphics: find the full-screen cards so subtitles step aside under them.
        Task { @MainActor in
            if let q = await GraphicStudio.measureFullFrames(p), self.projectFile == path { self.project = q; self.save() }
        }
        // Designs that were running when the app last quit carry on.
        let unfinished = p.graphics.filter { $0.isBusy }.map(\.id)
        if !unfinished.isEmpty { DispatchQueue.main.async { self.runGraphicJobs(unfinished) } }
        status = "Opened \(p.name). \(aiSummary)"
        Task { await rebuildPlayer(keepTime: 0) }
    }

    // MARK: - Player

    func rebuildPlayer(keepTime: Double? = nil) async {
        guard let p = project, !p.clips.isEmpty else { player.replaceCurrentItem(with: nil); return }
        let t = keepTime ?? currentTime
        if let old = built {
            let gen = AVAssetImageGenerator(asset: old.composition)
            gen.videoComposition = old.videoComposition
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 1920, height: 1080)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            if let img = try? await gen.image(at: CMTime(seconds: currentTime, preferredTimescale: 60000)).image { holdFrame = img }
        }
        do {
            staleGraphics = GraphicStudio.stale(p, analyses)
            subtitleCues = p.subtitles == nil ? [] : Captions.subtitleCues(p, analyses)
            let b = try await CompositionBuilder.build(p, speech: Sound.speech(p, analyses), proxies: useProxies, liveGraphics: liveGraphicIDs)
            built = b
            let item = AVPlayerItem(asset: b.composition)
            item.audioMix = b.audioMix
            item.videoComposition = b.videoComposition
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

    func checkpoint() {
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

    func afterEdit(_ message: String) {
        save()
        status = message
        Task { await rebuildPlayer() }
    }

    /// Runs engine edits on the current project as one undo step.
    func change(_ message: String, _ f: (inout Project, ProjectEditor.Analyses) -> Void) {
        guard var p = project else { return }
        checkpoint()
        f(&p, analyses)
        project = p
        afterEdit(message)
    }

    func setPacing(_ pacing: Pacing) {
        guard project != nil, project?.pacing != pacing else { return }
        change("Pacing: \(pacing.label).") { ProjectEditor.setPacing(&$0, $1, pacing) }
        status = "Pacing: \(pacing.label). Now \(formatTime(duration))."
    }

    func removeSource(asset: String, _ span: TimeSpan, note: String) {
        change("Removed \(String(format: "%.2fs", span.duration)). ⌘Z to undo.") { ProjectEditor.removeSource(&$0, $1, asset: asset, span, note: note) }
    }

    func restoreSource(asset: String, _ span: TimeSpan, message: String = "Restored") {
        change("\(message). ⌘Z to undo.") { ProjectEditor.restoreSource(&$0, $1, asset: asset, span) }
    }

    func restore(_ r: RemovedRange) { restoreSource(asset: r.assetId, r.span, message: "Restored “\(r.reason.label)”") }

    // MARK: - Timeline: B-roll, cut styles, markers

    /// Imports clips as B-roll and lays each over the story from the playhead (up to 5 s each, one after another).
    func addBroll(_ urls: [URL]) {
        guard project != nil else { return }
        Task {
            var t = currentTime
            var added: [String] = []
            for u in urls where !u.lastPathComponent.hasPrefix("._") {
                guard let m = try? await MediaProbe.probe(path: u.path), var p = project else { continue }
                checkpoint()
                if !p.media.contains(where: { $0.id == m.id }) { p.media.append(m) }
                p.broll.insert(m.id)
                if let loc = p.locate(t) {
                    let c = p.clips[loc.index]
                    let len = min(m.duration, 5, max(0.5, p.duration - t))
                    if let id = ProjectEditor.addOverlay(&p, asset: m.id, srcIn: 0, length: len, anchorAsset: c.assetId, anchorSource: loc.source) {
                        selectedOverlayID = id
                    }
                    t += len
                }
                project = p
                added.append(m.fileName)
            }
            afterEdit(added.isEmpty ? "Couldn't read those files." : "B-roll laid on V2: \(added.joined(separator: ", ")). Drag to move, ⌫ to remove.")
        }
    }

    func chooseBroll() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = true
        panel.message = "Choose B-roll to lay over the story at the playhead"
        if panel.runModal() == .OK { addBroll(panel.urls) }
    }

    /// Moves a B-roll shot so it starts at timeline time `t` (it stays pinned to the footage there).
    func moveOverlay(_ id: String, to t: Double) {
        guard let p = project, let loc = p.locate(max(0, min(p.duration - 0.05, t))) else { return }
        let c = p.clips[loc.index]
        change("Moved B-roll. ⌘Z to undo.") { q, _ in ProjectEditor.moveOverlay(&q, id: id, anchorAsset: c.assetId, anchorSource: loc.source) }
    }

    func removeSelectedOverlay() {
        guard let id = selectedOverlayID else { return }
        selectedOverlayID = nil
        change("Removed B-roll. ⌘Z to undo.") { q, _ in ProjectEditor.removeOverlay(&q, id: id) }
    }

    /// The cut nearest the playhead (index of the clip that starts there).
    var nearestCut: Int? {
        guard let p = project, p.clips.count > 1 else { return nil }
        var t = 0.0, best: (Int, Double)?
        for (i, c) in p.clips.enumerated() {
            if i > 0, best == nil || abs(t - currentTime) < best!.1 { best = (i, abs(t - currentTime)) }
            t += c.duration
        }
        return best?.0
    }

    func toggleDissolve() {
        guard let i = nearestCut, let p = project else { return }
        let on = (p.style(at: i)?.dissolve ?? 0) > 0
        change(on ? "Straight cut again." : "Dissolve (0.5 s) at the nearest cut. ⌘Z to undo.") { q, _ in ProjectEditor.setCutStyle(&q, at: i, dissolve: on ? 0 : 0.5) }
    }

    /// Moves the sound of the nearest cut earlier (J-cut, positive) or later (L-cut, negative), in 0.25 s steps.
    func nudgeSound(_ delta: Double) {
        guard let i = nearestCut, let p = project else { return }
        let lead = ((p.style(at: i)?.audioLead ?? 0) + delta)
        let msg = abs(lead) < 0.01 ? "Sound cuts with the picture." : lead > 0 ? String(format: "J-cut: sound %.2f s early.", lead) : String(format: "L-cut: sound runs %.2f s on.", -lead)
        change(msg + " ⌘Z to undo.") { q, _ in ProjectEditor.setCutStyle(&q, at: i, audioLead: abs(lead) < 0.01 ? 0 : lead) }
    }

    func addMarkerHere() {
        guard let p = project, let loc = p.locate(currentTime) else { return }
        let c = p.clips[loc.index]
        change("Marker added. ⌘Z to undo.") { q, _ in ProjectEditor.addMarker(&q, asset: c.assetId, source: loc.source, note: "Marker \(q.markers.count + 1)") }
    }

    // MARK: - Reference style (Stage 8)

    /// "Cut it like this video": measures a reference and matches pauses, zooms and the graphics look to it.
    func chooseReference() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.message = "Choose a video whose style you want this edit to match"
        guard panel.runModal() == .OK, let url = panel.url, project != nil, let dir = projectDir else { return }
        busy = true
        status = "Studying \(url.lastPathComponent)…"
        Task {
            let started = Date()
            do {
                var ref = try await Task.detached {
                    try StyleAnalyzer.analyze(path: url.path, workDir: dir + "/reference-style") { step in
                        Task { @MainActor in self.status = "Studying the reference: " + step + "…" }
                    }
                }.value
                self.status = "Studying the reference: measuring how its text moves…"
                ref.entrances = await Motion.referenceEntrances(url.path, workDir: dir + "/reference-style/motion")
                guard var p = self.project else { self.busy = false; return }
                if let pp = self.project { ProjectFiles.snapshot(pp, path: self.projectFile ?? dir + "/project.json", force: true) }
                self.checkpoint()
                let notes = StyleMatch.apply(ref, to: &p, self.analyses)
                // Zooms tighten on whoever is talking.
                if !p.punches.isEmpty {
                    let an = Analyzer(projectDir: dir), media = p.media, ids = Set(p.clips.map(\.videoAsset))
                    let faces = await Task.detached { () -> [String: FaceActivity.Track] in
                        var f: [String: FaceActivity.Track] = [:]
                        for id in ids { if let m = media.first(where: { $0.id == id }) { f[id] = try? an.faces(m) } }
                        return f
                    }.value
                    Punches.aim(&p, faces: faces)
                }
                self.project = p
                self.save()
                self.chat.append(EditAgent.Turn(role: "user", text: "Match the style of \(ref.name)"))
                var turn = EditAgent.Turn(role: "editor", text: "Studied \(ref.name) (\(Int(ref.analysedSeconds))s): \(ref.measured). \(ref.summary)")
                turn.applied = notes
                self.chat.append(turn)
                self.saveChat()
                self.status = String(format: "Matched %@ in %.0fs. ⌘Z to undo.", ref.name, Date().timeIntervalSince(started))
                await self.rebuildPlayer()
            } catch { self.errorMessage = "Couldn't study the reference: \(error.localizedDescription)"; self.status = "Reference failed" }
            self.busy = false
        }
    }

    /// Points new zooms at whoever is talking (faces measured off the main thread, cached per clip).
    func aimPunches() {
        guard let p = project, let dir = projectDir, p.punches.contains(where: { $0.zoom > 1.001 && $0.cx == 0.5 && $0.cy == 0.4 }) else { return }
        let an = Analyzer(projectDir: dir), media = p.media, ids = Set(p.clips.map(\.videoAsset))
        Task {
            let faces = await Task.detached { () -> [String: FaceActivity.Track] in
                var f: [String: FaceActivity.Track] = [:]
                for id in ids { if let m = media.first(where: { $0.id == id }) { f[id] = try? an.faces(m) } }
                return f
            }.value
            guard var q = self.project else { return }
            Punches.aim(&q, faces: faces)
            self.project = q
            self.save()
            await self.rebuildPlayer()
        }
    }

    // MARK: - Proxies and versions (Stage 9)

    private var proxyJobs: Set<String> = []

    /// Makes light proxies of big footage in the background, two at a time; playback switches over as each is ready.
    func makeProxies() {
        guard let p = project, let dir = projectDir else { return }
        let todo = p.media.filter { m in Proxies.needs(m) && !proxyJobs.contains(m.id)
            && !(p.proxies[m.id].map { FileManager.default.fileExists(atPath: $0) } ?? false) }
        guard !todo.isEmpty else { return }
        todo.forEach { proxyJobs.insert($0.id) }
        let total = todo.count
        proxyStatus = "Making proxies: 0 of \(total)"
        Task {
            var done = 0
            await withTaskGroup(of: (String, String?, String?).self) { group in
                var it = todo.makeIterator()
                func next() {
                    guard let m = it.next() else { return }
                    group.addTask {
                        do { return (m.id, try Proxies.make(m, projectDir: dir), nil) } catch { return (m.id, nil, "\(m.fileName): \(error.localizedDescription)") }
                    }
                }
                next(); next()
                for await (id, path, err) in group {
                    done += 1
                    self.proxyJobs.remove(id)
                    if let path, var q = self.project { q.proxies[id] = path; self.project = q; self.save() }
                    if let err { self.errorMessage = "Proxy failed — " + err }
                    self.proxyStatus = done < total ? "Making proxies: \(done) of \(total)" : nil
                    next()
                }
            }
            if self.useProxies { await self.rebuildPlayer() }
            self.status = "Proxies ready: big footage now plays from light copies (export still uses the originals)."
        }
    }

    var versions: [ProjectFiles.Version] {
        guard let dir = projectDir else { return [] }
        return ProjectFiles.versions(projectFile ?? dir + "/project.json")
    }

    /// Goes back to a saved version (undoable).
    func restoreVersion(_ v: ProjectFiles.Version) {
        guard let old = try? ProjectFiles.load(v.path), let p = project, let dir = projectDir else { errorMessage = "That version can't be read."; return }
        ProjectFiles.snapshot(p, path: projectFile ?? dir + "/project.json", force: true)
        checkpoint()
        project = old
        save()
        status = "Back to the version from \(v.date.formatted(date: .abbreviated, time: .shortened)). ⌘Z to undo."
        Task { await rebuildPlayer() }
    }

    // MARK: - Graphics (designed from scratch by the design agent, rendered with transparency)

    var selectedGraphic: Graphic? { project?.graphics.first { $0.id == selectedGraphicID } }

    /// Changes graphics without touching the cut. Undoable unless it's a job reporting back.
    func graphicsChange(_ message: String?, undoStep: Bool = true, rebuild: Bool = true, _ f: (inout Project) -> Void) {
        guard var p = project else { return }
        if undoStep { checkpoint() }
        f(&p)
        project = p
        save()
        if let message { status = message }
        if rebuild { Task { await rebuildPlayer() } }
    }

    /// A new graphic at the playhead, designed from the editor's own description.
    func newGraphic(brief: String, seconds: Double) {
        let text = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let p = project, let loc = p.locate(currentTime) else { return }
        let c = p.clips[loc.index]
        let label = String(text.split(separator: "\n").first?.prefix(40) ?? "Graphic")
        let g = Graphic(label: label, brief: text, anchorAsset: c.assetId, anchorSource: loc.source,
                        duration: max(0.5, min(60, seconds, p.duration - currentTime)))
        graphicsChange("Designing “\(label)”. It appears on the G lane when it's ready (a few minutes).", rebuild: false) { $0.graphics.append(g) }
        selectedGraphicID = g.id; selectedOverlayID = nil; selectedClipID = nil
        runGraphicJobs([g.id])
    }

    /// Graphics drawn live from their files in the preview (their renders are left out of the picture).
    var liveGraphicIDs: Set<String> {
        guard liveGraphics, let p = project, let dir = projectDir, GraphicStudio.runtimeScript() != nil else { return [] }
        // Card graphics play inside the composition (the speaker box is drawn over them), not as live pages.
        return Set(p.graphics.filter { !$0.captions && $0.layout != "card" && FileManager.default.fileExists(atPath: GraphicStudio.folder(dir, $0.id) + "/index.html")
            && ($0.status == .ready || $0.needsRender == true) }.map(\.id))
    }

    // MARK: Instant graphic changes (no designer)

    func graphicTexts(_ id: String) -> [String] { projectDir.map { GraphicStudio.texts($0, id) } ?? [] }
    func graphicColors(_ id: String) -> [String] { projectDir.map { GraphicStudio.colors($0, id) } ?? [] }

    /// Changes a word or a colour in the graphic's files; the live preview shows it at once, export renders it.
    func replaceInGraphic(_ id: String, _ old: String, _ new: String) {
        guard let dir = projectDir, GraphicStudio.replace(dir, id, text: old, with: new) else { return }
        graphicsChange("Changed “\(old)” to “\(new)”. It's rendered again when you export.", rebuild: !liveGraphicIDs.contains(id)) { p in
            if let i = p.graphics.firstIndex(where: { $0.id == id }) { p.graphics[i].needsRender = true }
        }
    }

    /// Moves or resizes a graphic (shares of the frame; scale 1 = as designed). No render needed.
    func nudgeGraphic(_ id: String, x: Double? = nil, y: Double? = nil, scale: Double? = nil) {
        graphicsChange(nil, undoStep: true, rebuild: !liveGraphicIDs.contains(id)) { p in
            guard let i = p.graphics.firstIndex(where: { $0.id == id }) else { return }
            var n = p.graphics[i].nudge ?? Graphic.Nudge()
            if let x { n.x = max(-0.5, min(0.5, x)) }
            if let y { n.y = max(-0.5, min(0.5, y)) }
            if let scale { n.scale = max(0.3, min(2.5, scale)) }
            p.graphics[i].nudge = n.isIdentity ? nil : n
        }
    }

    /// Renders the graphics changed by hand, before an export.
    func renderChangedGraphics() async {
        guard let dir = projectDir, let p = project else { return }
        for g in p.graphics where g.needsRender == true {
            status = "Rendering “\(g.label)” with your changes…"
            if let r = try? await GraphicStudio.rerender(g, projectDir: dir), let i = project?.graphics.firstIndex(where: { $0.id == g.id }) {
                project?.graphics[i] = r
            }
        }
        save()
    }

    // MARK: Subtitles and colour

    func setSubtitles(_ on: Bool) {
        change(on ? "Subtitles on. ⌘Z to undo." : "Subtitles off. ⌘Z to undo.") { p, _ in p.subtitles = on ? (p.subtitles ?? Subtitles()) : nil }
    }

    func setSubtitleSize(_ size: Double) {
        guard project?.subtitles != nil else { return }
        graphicsChange(nil, undoStep: false) { $0.subtitles?.size = max(0.025, min(0.09, size)) }
    }

    func fixWord(_ word: String, to: String) {
        let w = word.trimmingCharacters(in: .whitespaces), t = to.trimmingCharacters(in: .whitespaces)
        guard !w.isEmpty, !t.isEmpty else { return }
        change("“\(w)” is now spelled “\(t)” in the subtitles. ⌘Z to undo.") { p, _ in p.wordFixes[w] = t }
    }

    /// Live while dragging a slider: one undo step per adjustment session (call with undo: true at the start).
    func setGrade(_ g: ColorGrade, undo: Bool = false) {
        graphicsChange(nil, undoStep: undo) { $0.grade = g }
    }

    func applyLook(_ name: String) {
        guard var g = ColorGrade.look(name) else { return }
        g.cameras = project?.grade.cameras ?? [:]
        g.lut = project?.grade.lut
        graphicsChange("Look: \(name). ⌘Z to undo.") { $0.grade = g }
    }

    func chooseLUT() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "cube")].compactMap { $0 }
        panel.message = "Choose a .cube LUT"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard LUT.load(url.path) != nil else { errorMessage = "That LUT couldn't be read (3D .cube files only)."; return }
        graphicsChange("LUT \(url.lastPathComponent). ⌘Z to undo.") { $0.grade.lut = url.path; $0.grade.lutAmount = 1 }
    }

    func matchCameras() {
        guard let p = project else { return }
        status = "Matching the cameras…"
        Task {
            let cams = await CameraMatcher.match(p)
            guard self.project != nil else { return }
            self.graphicsChange(cams.isEmpty ? "Only one camera: nothing to match." : "Matched \(cams.count + 1) cameras to the first. ⌘Z to undo.") { $0.grade.cameras = cams }
        }
    }

    func exportPremiere() {
        guard let p = project else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(p.name).xml"
        if let dir = projectDir { panel.directoryURL = URL(fileURLWithPath: dir) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            await renderChangedGraphics()
            guard let p = self.project else { return }
            do {
                try PremiereXML.write(p, to: url.path)
                if p.subtitles != nil {
                    try? Captions.srt(Captions.subtitleCues(p, self.analyses)).write(to: url.deletingPathExtension().appendingPathExtension("srt"), atomically: true, encoding: .utf8)
                }
                self.status = "Saved for Premiere: \(url.lastPathComponent). In Premiere: File → Import."
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { self.errorMessage = error.localizedDescription }
        }
    }

    /// Asks the designer to change the selected graphic.
    func reviseSelectedGraphic(_ change: String, seconds: Double? = nil) {
        guard let g = selectedGraphic else { return }
        var text = change.trimmingCharacters(in: .whitespacesAndNewlines)
        if let s = seconds, abs(s - g.duration) > 0.05 {
            text += (text.isEmpty ? "" : " ") + String(format: "Make it %.1f seconds long (retime the animation to fit).", s)
        }
        guard !text.isEmpty else { return }
        graphicsChange("Changing “\(g.label)”…", rebuild: false) { p in
            guard let i = p.graphics.firstIndex(where: { $0.id == g.id }) else { return }
            if let s = seconds { p.graphics[i].duration = max(0.5, p.graphics[i].captions ? s : min(60, s)) }
            p.graphics[i].pending = [p.graphics[i].pending, text].compactMap { $0 }.joined(separator: " Also: ")
            p.graphics[i].status = .queued
        }
        runGraphicJobs([g.id])
    }

    func retryGraphic(_ id: String) {
        graphicsChange(nil, undoStep: false, rebuild: false) { p in
            if let i = p.graphics.firstIndex(where: { $0.id == id }) { p.graphics[i].status = .queued }
        }
        runGraphicJobs([id])
    }

    /// Switches a graphic to an earlier (or later) rendered version, without designing anything.
    func useGraphicVersion(_ v: Int) {
        guard let g = selectedGraphic, let dir = projectDir else { return }
        let movie = GraphicStudio.folder(dir, g.id) + "/renders/v\(v).mov"
        guard FileManager.default.fileExists(atPath: movie) else { status = "Version \(v)'s render is missing."; return }
        graphicsChange("Using version \(v) of “\(g.label)”. ⌘Z to undo.") { p in
            if let i = p.graphics.firstIndex(where: { $0.id == g.id }) {
                p.graphics[i].version = v; p.graphics[i].movie = movie; p.graphics[i].status = .ready
            }
        }
    }

    func moveGraphic(_ id: String, to t: Double) {
        guard let p = project, let loc = p.locate(max(0, min(p.duration - 0.05, t))) else { return }
        let c = p.clips[loc.index]
        graphicsChange("Moved graphic. ⌘Z to undo.") { p in
            if let i = p.graphics.firstIndex(where: { $0.id == id }) { p.graphics[i].anchorAsset = c.assetId; p.graphics[i].anchorSource = loc.source }
        }
    }

    func removeSelectedGraphic() {
        guard let id = selectedGraphicID else { return }
        selectedGraphicID = nil
        graphicsChange("Removed graphic. ⌘Z to undo.") { $0.graphics.removeAll { $0.id == id } }
    }

    /// Re-times a graphic to the words now under it (after the edit changed).
    func updateGraphicToEdit(_ id: String) {
        guard project?.graphics.contains(where: { $0.id == id }) == true else { return }
        selectedGraphicID = id
        reviseSelectedGraphic("The edit changed underneath this graphic: the words and their timings in brief.md and reference/words.json are new. Re-time everything to match them exactly; keep the look.")
    }

    /// Designed captions for the whole edit (word-level, in the editor's chosen style).
    func addCaptions(brief: String) {
        guard let p = project else { return }
        let sw = StoryWords(p, analyses)
        let placed = sw.entries.compactMap { e in p.timelineTime(asset: e.assetId, source: e.word.start).map { (e, $0) } }
        guard let (first, t0) = placed.min(by: { $0.1 < $1.1 }), let (last, _) = placed.max(by: { $0.1 < $1.1 }) else {
            status = "There are no words in the edit to caption."; return
        }
        let t1 = p.wordEnd(asset: last.assetId, start: last.word.start, end: last.word.end) ?? p.duration
        let text = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        var g = Graphic(label: "Captions", brief: text.isEmpty ? "Clean, readable captions in the house style." : text,
                        anchorAsset: first.assetId, anchorSource: first.word.start, duration: min(p.duration - t0, t1 - t0 + 0.4))
        g.captions = true
        graphicsChange("Designing captions for the whole edit. They appear on the G lane when ready.", rebuild: false) { $0.graphics.append(g) }
        selectedGraphicID = g.id; selectedOverlayID = nil; selectedClipID = nil; selectedSoundID = nil
        runGraphicJobs([g.id])
    }

    // MARK: - Sound (music and effects, pinned to the story like B-roll)

    var selectedSound: SoundClip? { project?.sounds.first { $0.id == selectedSoundID } }

    /// Picks a music track or sound effect and lays it at the playhead.
    func chooseSound(_ kind: SoundClip.Kind) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie]
        panel.message = kind == .music ? "Choose a music track" : "Choose a sound effect"
        guard panel.runModal() == .OK, let url = panel.url, let p = project, let loc = p.locate(currentTime) else { return }
        guard let len = Sound.probeDuration(url.path), len > 0 else { errorMessage = "Couldn't read \(url.lastPathComponent)"; return }
        let c = p.clips[loc.index]
        // Music runs to the end of the edit (or the song); an effect plays whole.
        let room = p.duration - currentTime
        let s = SoundClip(kind: kind, path: url.path, duration: min(len, room), anchorAsset: c.assetId, anchorSource: loc.source)
        let note = kind == .music && len < room - 0.5 ? String(format: " The song is %.0fs shorter than the rest of the edit.", room - len) : ""
        graphicsChange("Added \(kind == .music ? "music" : "sound effect") “\(s.name)”.\(note) ⌘Z to undo.") { p in
            if !p.soundFiles.contains(where: { $0.path == url.path }) { p.soundFiles.append(SoundFile(path: url.path, duration: len)) }
            p.sounds.append(s)
        }
        selectedSoundID = s.id; selectedGraphicID = nil; selectedOverlayID = nil; selectedClipID = nil
    }

    func moveSound(_ id: String, to t: Double) {
        guard let p = project, let loc = p.locate(max(0, min(p.duration - 0.05, t))) else { return }
        let c = p.clips[loc.index]
        graphicsChange("Moved sound. ⌘Z to undo.") { p in
            if let i = p.sounds.firstIndex(where: { $0.id == id }) { p.sounds[i].anchorAsset = c.assetId; p.sounds[i].anchorSource = loc.source }
        }
    }

    func setSoundLevel(_ id: String, gain: Double? = nil, duck: Double? = nil) {
        graphicsChange(nil) { p in
            guard let i = p.sounds.firstIndex(where: { $0.id == id }) else { return }
            if let gain { p.sounds[i].gainDb = max(-40, min(12, gain)) }
            if let duck { p.sounds[i].duckDb = max(0, min(40, duck)) }
        }
    }

    func removeSelectedSound() {
        guard let id = selectedSoundID else { return }
        selectedSoundID = nil
        graphicsChange("Removed sound. ⌘Z to undo.") { $0.sounds.removeAll { $0.id == id } }
    }

    func setLoudness(_ lufs: Double?) {
        graphicsChange(lufs.map { String(format: "Exports will be brought to %.0f LUFS.", $0) } ?? "Exports keep their own loudness.", rebuild: false) {
            $0.mix.loudness = lufs
        }
    }

    func revealGraphicFiles() {
        guard let g = selectedGraphic, let dir = projectDir else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: GraphicStudio.folder(dir, g.id) + "/index.html")])
    }

    /// Graphics being designed now, and the step each is on.
    @Published var graphicSteps: [String: String] = [:]

    /// Runs design jobs in the background, one at a time per graphic; the project updates when each lands.
    func runGraphicJobs(_ ids: [String]) {
        guard let dir = projectDir else { return }
        for id in ids where graphicSteps[id] == nil {
            guard let g = project?.graphics.first(where: { $0.id == id }), let snapshot = project else { continue }
            graphicSteps[id] = "Starting"
            let an = analyses, started = Date()
            Task.detached { [weak self] in
                var result = g
                do {
                    result = try await GraphicStudio.design(g, project: snapshot, analyses: an, projectDir: dir) { step in
                        Task { @MainActor in self?.graphicSteps[id] = step }
                    }
                } catch {
                    result.status = .failed
                    result.message = error.localizedDescription
                }
                let done = result
                await MainActor.run {
                    guard let self else { return }
                    self.graphicSteps[id] = nil
                    // The editor may have moved or changed it meanwhile: keep their placement, take the new render.
                    self.graphicsChange(nil, undoStep: false) { p in
                        guard let i = p.graphics.firstIndex(where: { $0.id == id }) else { return }
                        let laterChange = p.graphics[i].pending != nil && p.graphics[i].pending != g.pending
                        p.graphics[i].status = done.status
                        p.graphics[i].message = done.message
                        if done.status == .ready {
                            p.graphics[i].version = done.version; p.graphics[i].movie = done.movie
                            p.graphics[i].revisions = done.revisions; p.graphics[i].duration = done.duration
                            p.graphics[i].speechKey = done.speechKey
                            p.graphics[i].pending = laterChange ? p.graphics[i].pending : nil
                        }
                        if laterChange { p.graphics[i].status = .queued }
                    }
                    let mins = Int(Date().timeIntervalSince(started) / 60), secs = Int(Date().timeIntervalSince(started)) % 60
                    self.status = done.status == .ready
                        ? "Graphic “\(done.label)” is ready (\(mins)m \(secs)s)."
                        : "Graphic “\(done.label)” failed: \(done.message ?? "unknown error")"
                    if let g2 = self.project?.graphics.first(where: { $0.id == id }), g2.status == .queued { self.runGraphicJobs([id]) }
                }
            }
        }
    }

    func deleteSelectedClip() {
        guard let id = selectedClipID, let c = clips.first(where: { $0.id == id }) else { return }
        selectedClipID = nil
        removeSource(asset: c.assetId, TimeSpan(c.srcIn, c.srcOut), note: "Clip deleted on the timeline")
    }

    func splitAtPlayhead() {
        guard let p = project, let loc = p.locate(currentTime) else { return }
        let c = p.clips[loc.index]
        let fd = p.asset(c.assetId)?.frameDuration ?? frame
        guard loc.source > c.srcIn + fd, loc.source < c.srcOut - fd else { status = "Too close to an edit to split"; return }
        change("Split at \(formatTime(currentTime, fps: fps))") { ProjectEditor.split(&$0, $1, asset: c.assetId, atSource: loc.source) }
    }

    // Trimming: live preview while dragging, committed as a source decision on release.
    func trimPreview(clipID: String, leftEdge: Bool, delta: Double) {
        guard let base = project?.clips, let i = base.firstIndex(where: { $0.id == clipID }),
              let asset = project?.asset(base[i].assetId) else { return }
        var cl = base
        var c = cl[i]
        let fd = asset.frameDuration
        let d = (delta / fd).rounded() * fd
        if leftEdge {
            let lower = i > 0 && cl[i - 1].assetId == c.assetId && cl[i - 1].srcOut <= c.srcIn ? cl[i - 1].srcOut : 0
            c.srcIn = min(max(lower, c.srcIn + d), c.srcOut - fd)
        } else {
            let upper = i + 1 < cl.count && cl[i + 1].assetId == c.assetId && cl[i + 1].srcIn >= c.srcOut ? cl[i + 1].srcIn : asset.duration
            c.srcOut = max(min(upper, c.srcOut + d), c.srcIn + fd)
        }
        cl[i] = c
        trimPreview = cl
    }

    func commitTrim(clipID: String) {
        guard let preview = trimPreview, let old = project?.clips.first(where: { $0.id == clipID }),
              let new = preview.first(where: { $0.id == clipID }) else { trimPreview = nil; return }
        trimPreview = nil
        let id = old.assetId
        guard abs(new.srcIn - old.srcIn) > 1e-6 || abs(new.srcOut - old.srcOut) > 1e-6 else { return }
        change("Trimmed. ⌘Z to undo.") { p, an in
            if new.srcIn > old.srcIn + 1e-6 { ProjectEditor.removeSource(&p, an, asset: id, TimeSpan(old.srcIn, new.srcIn), note: "Trimmed head") }
            else if new.srcIn < old.srcIn - 1e-6 { ProjectEditor.restoreSource(&p, an, asset: id, TimeSpan(new.srcIn, old.srcIn)) }
            if new.srcOut < old.srcOut - 1e-6 { ProjectEditor.removeSource(&p, an, asset: id, TimeSpan(new.srcOut, old.srcOut), note: "Trimmed tail") }
            else if new.srcOut > old.srcOut + 1e-6 { ProjectEditor.restoreSource(&p, an, asset: id, TimeSpan(old.srcOut, new.srcOut)) }
        }
    }

    // Transcript edits. `selectedWords` counts words across all clips in story order.
    var story: StoryWords { StoryWords(project ?? Project(name: "", media: [], clips: [], removed: [], pacing: .tight), analyses) }

    func removeSelectedWords() {
        guard let sel = selectedWords else { return }
        let sw = story
        guard sel.upperBound < sw.entries.count else { return }
        let text = sw.entries[sel].map(\.word.text).joined(separator: " ")
        selectedWords = nil
        change("Removed “\(text.prefix(40))”. ⌘Z to undo.") { p, an in
            for part in sw.split(sel) { ProjectEditor.removeWords(&p, an, asset: part.assetId, part.range, note: "“\(text)”") }
        }
    }

    func restoreSelectedWords() {
        guard let sel = selectedWords else { return }
        let sw = story
        guard sel.upperBound < sw.entries.count else { return }
        selectedWords = nil
        change("Restored words. ⌘Z to undo.") { p, an in
            for part in sw.split(sel) { ProjectEditor.restoreWords(&p, an, asset: part.assetId, part.range) }
        }
    }

    func isKept(_ e: StoryWords.Entry) -> Bool { ProjectEditor.isKept(e.word, asset: e.assetId, in: clips) }

    // Clips and takes.
    func useTake(group: String, take: Int) {
        change("Using another take. ⌘Z to undo.") { ProjectEditor.useTake(&$0, $1, group: group, take: take) }
        if let g = project?.takeGroups.first(where: { $0.id == group }) {
            let t = g.takes[g.chosen]
            if let w = analyses[t.assetId]?.words { player.pause(); seek(max(0, playPoint(asset: t.assetId, source: w[t.from].start) - 1)) }
        }
    }

    func setExcluded(_ assetId: String, _ out: Bool) {
        let name = project?.asset(assetId)?.fileName ?? "clip"
        change(out ? "Left out \(name)" : "Put back \(name)") { ProjectEditor.setExcluded(&$0, $1, asset: assetId, out) }
    }

    /// Moves a clip earlier (-1) or later (+1) in the story.
    func moveClip(_ assetId: String, by delta: Int) {
        guard let p = project else { return }
        var ids = p.storyOrder.map(\.id) + p.media.map(\.id).filter { id in !p.storyOrder.contains { $0.id == id } }
        guard let i = ids.firstIndex(of: assetId) else { return }
        let j = max(0, min(ids.count - 1, i + delta))
        guard i != j else { return }
        ids.swapAt(i, j)
        change("Moved \(p.asset(assetId)?.fileName ?? "clip")") { ProjectEditor.setOrder(&$0, $1, ids) }
    }

    // Multicam.
    /// The piece of the edit under the playhead and its multicam group, if it has one.
    var shotHere: (clip: Clip, group: MulticamGroup)? {
        guard let p = project, let loc = p.locate(currentTime) else { return nil }
        let c = p.clips[loc.index]
        guard let g = p.multicam.first(where: { $0.audio == c.assetId }) else { return nil }
        return (c, g)
    }

    /// Shows angle `n` (1-based) for the shot under the playhead. The sound doesn't change.
    func switchAngle(_ n: Int) {
        guard let (c, g) = shotHere, n >= 1, n <= g.angles.count else { return }
        let id = g.angles[n - 1].assetId
        guard c.videoAsset != id else { return }
        let t = currentTime
        change("Angle \(n) for this shot. ⌘Z to undo.") { ProjectEditor.setAngle(&$0, $1, asset: c.assetId, TimeSpan(c.srcIn, c.srcOut), angle: id) }
        seek(t)
    }

    /// Hands the shot under the playhead back to the automatic angle choice.
    func automaticAngleHere() {
        guard let (c, _) = shotHere else { return }
        let t = currentTime
        change("Automatic angle for this shot. ⌘Z to undo.") { ProjectEditor.setAngle(&$0, $1, asset: c.assetId, TimeSpan(c.srcIn, c.srcOut), angle: nil) }
        seek(t)
    }

    /// Takes the sound and transcript from another camera (transcribing it first if needed). Edits carry over.
    func useForSound(_ angle: String, in group: String) {
        guard let dir = projectDir, let m = project?.asset(angle) else { return }
        busy = true
        let pacing = project?.pacing ?? .tight
        Task {
            let analyzer = Analyzer(projectDir: dir)
            analyzer.progress = { stage in Task { @MainActor in self.status = "\(m.fileName): " + stage.rawValue + "…" } }
            do {
                let out = try await analyzer.analyze(path: m.path, pacing: pacing, transcribe: true)
                analyses[angle] = out.analysis
                guard var p = project else { busy = false; return }
                checkpoint()
                ProjectEditor.setSoundAngle(&p, analyses, group: group, to: angle, findings: out.flubs.findings)
                let an = analyses
                p = await Task.detached { var q = p; Multicam.prepare(&q, an, analyzer: analyzer); return q }.value
                ProjectEditor.replan(&p, an)
                project = p
                busy = false
                afterEdit("Sound now from \(m.fileName); your edits carried over. ⌘Z to undo.")
            } catch {
                busy = false
                errorMessage = "Couldn't use \(m.fileName) for sound: \(error.localizedDescription)"
            }
        }
    }

    /// Syncs the cameras again and redoes the automatic angle choice (your angle picks are kept).
    func resyncCameras() {
        guard let p0 = project, let dir = projectDir else { return }
        busy = true
        status = "Syncing cameras by their sound…"
        let an = analyses
        Task {
            let analyzer = Analyzer(projectDir: dir)
            var p = await Task.detached { () -> Project in
                var q = p0
                q.multicam = Multicam.merge(Multicam.findGroups(q.media, an, wav: { analyzer.samples($0) }), into: q.multicam)
                Multicam.prepare(&q, an, analyzer: analyzer) { msg in Task { @MainActor in self.status = msg + "…" } }
                return q
            }.value
            checkpoint()
            ProjectEditor.replan(&p, an)
            project = p
            busy = false
            afterEdit(p.multicam.isEmpty ? "No cameras recorded the same moment." : "Cameras synced again; your angle picks are kept. ⌘Z to undo.")
        }
    }

    func rematchTakes() {
        change("Takes matched again (your picks kept)") { ProjectEditor.matchTakes(&$0, $1) }
    }

    /// Timeline time of a moment in a clip, if it's in the edit.
    func timelineTime(asset: String, source s: Double) -> Double? {
        var t = 0.0
        for c in clips {
            if c.assetId == asset && s >= c.srcIn && s < c.srcOut { return t + (s - c.srcIn) }
            t += c.duration
        }
        return nil
    }

    /// Where a removed source range sits in the edit: the edit point it was cut out at.
    func editPoint(forRemoved r: RemovedRange) -> Double { playPoint(asset: r.assetId, source: r.span.end - 1e-3) }

    /// Timeline time where a moment of a clip is, or where it would be (the next kept moment of that clip).
    func playPoint(asset: String, source s: Double) -> Double {
        if let t = timelineTime(asset: asset, source: s) { return t }
        var t = 0.0, best: Double?
        for c in clips {
            if c.assetId == asset && c.srcIn >= s { best = best.map { min($0, t) } ?? t }
            t += c.duration
        }
        return best ?? t
    }

    // MARK: - Plain-English editing

    /// Sends what the editor typed to the edit agent. The answer is applied as one undoable change,
    /// offered as a suggestion, answered, or turned into one short question.
    func sendChat(_ text: String) {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !chatBusy, let p = project, !analyses.isEmpty else { return }
        let ctx = EditAgent.Context(project: p, analyses: analyses, playhead: currentTime, selection: selectedWords,
                                    selectedClipID: selectedClipID, history: chat)
        chat.append(EditAgent.Turn(role: "user", text: request))
        saveChat()
        chatBusy = true
        status = "Thinking about “\(request)”…"
        let started = Date()
        let dir = projectDir
        Task.detached(priority: .userInitiated) {
            var result = Result { try EditAgent.ask(request, context: ctx) }
            // Stock footage the answer asks for is downloaded before anything is applied.
            var stockMedia: [MediaAsset] = [], stockNotes: [String] = []
            if case .success(var ans) = result, let dir, ans.operations.contains(where: { $0.op == "stock" || ($0.op == "graphic" && !($0.stock ?? []).isEmpty) }) {
                let prep = await Stock.prepare(ans.operations, projectDir: dir) { s in Task { @MainActor in self.status = s } }
                ans.operations = prep.ops; stockMedia = prep.media; stockNotes = prep.notes
                result = .success(ans)
            }
            await MainActor.run {
                self.chatBusy = false
                switch result {
                case .failure(let e):
                    var t = EditAgent.Turn(role: "editor", text: "I couldn't reach the AI: \(e.localizedDescription)")
                    t.failed = true
                    self.chat.append(t)
                    self.status = "AI unavailable"
                case .success(let ans):
                    self.handle(ans, stock: stockMedia, notes: stockNotes)
                    self.status = String(format: "Answered in %.0fs", Date().timeIntervalSince(started))
                }
                self.saveChat()
            }
        }
    }

    private func handle(_ ans: EditAgent.Answer, stock: [MediaAsset] = [], notes: [String] = []) {
        var turn = EditAgent.Turn(role: "editor", text: ans.reply)
        turn.mode = ans.mode
        switch ans.mode {
        case "apply":
            // The editor may have changed the cut while the AI was thinking: apply to what's there now.
            guard var cur = project else { break }
            Stock.attach(stock, to: &cur)
            if !notes.isEmpty { turn.text += " (Stock: \(notes.joined(separator: "; ")))" }
            let out = EditAgent.apply(ans.operations, to: cur, analyses: analyses)
            if out.undo {
                if canUndo { undo(); turn.applied = ["Undid the last change"] } else { turn.text += " (There's nothing to undo.)" }
            } else if EditAgent.isDrastic(before: cur, after: out.project) {
                setSuggestion(ans.operations, on: &turn)
                turn.text += " That would cut more than half the edit, so I haven't done it yet. Press Apply if you're sure."
            } else if !out.applied.isEmpty {
                commit(out, into: &turn)
            }
            if let wi = out.seekWord {
                let sw = story
                if wi < sw.entries.count {
                    let e = sw.entries[wi]
                    player.pause()
                    seek(playPoint(asset: e.assetId, source: e.word.start + 0.001))
                }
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
        if let p = project, let dir = projectDir { ProjectFiles.snapshot(p, path: projectFile ?? dir + "/project.json", force: true) }
        checkpoint()
        project = out.project
        if let dir = projectDir, var p = project, SoundLibrary.adopt(&p, projectDir: dir) > 0 { project = p }
        aimPunches()
        turn.applied = out.applied
        turn.previewAt = out.previewAt
        turn.previewAsset = out.previewAsset
        afterEdit(out.applied.count == 1 ? out.applied[0] + ". ⌘Z to undo." : "\(out.applied.count) changes. ⌘Z undoes them all.")
        runGraphicJobs(out.graphicJobs)
        if out.matchCameras { matchCameras() }
        if let s = out.previewAt, let a = out.previewAsset { player.pause(); seek(max(0, playPoint(asset: a, source: s) - 2)) }
    }

    private func setSuggestion(_ ops: [EditAgent.Operation], on turn: inout EditAgent.Turn) {
        guard let p = project else { return }
        let preview = EditAgent.apply(ops, to: p, analyses: analyses)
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
        guard let i = chat.firstIndex(where: { $0.id == turnID }), let cur = project else { return }
        let out = EditAgent.apply(chat[i].suggested, to: cur, analyses: analyses)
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
        let asset = turn.previewAsset ?? project?.media.first?.id ?? ""
        seek(max(0, playPoint(asset: asset, source: s) - 2))
        player.play()
    }

    func clearChat() { chat = []; saveChat() }

    private func saveChat() {
        guard let dir = projectDir else { return }
        EditAgent.saveHistory(chat, projectDir: dir)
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
                await self.renderChangedGraphics()
                let p = self.project ?? p
                let an = self.analyses
                let cues = Captions.subtitleCues(p, an)
                let note = try await Exporter.exportMovie(p, to: url.path, preset: preset, speech: Sound.speech(p, an),
                                                          subtitles: p.subtitles == nil ? [] : cues) { f in
                    Task { @MainActor in self.exportProgress = f }
                }
                // A captions file beside the movie, for YouTube or any player.
                let srt = url.deletingPathExtension().appendingPathExtension("srt")
                try? Captions.srt(cues).write(to: srt, atomically: true, encoding: .utf8)
                if let dir = self.projectDir { GraphicLibrary.keep(p, projectDir: dir) }
                status = String(format: "Exported %@ (+ captions .srt) in %.0fs", url.lastPathComponent, Date().timeIntervalSince(started))
                    + (note.map { " — " + $0 } ?? "")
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
        if let f = Self.projectFile(in: url) { openProject(at: f) } else { importClip(url) }
    }

    /// Several clips opened together make one new project (a project file or folder opens as itself).
    func open(_ urls: [URL]) {
        let projects = urls.compactMap { Self.projectFile(in: $0) }
        let clips = urls.filter { Self.projectFile(in: $0) == nil && !$0.hasDirectoryPath && !$0.lastPathComponent.hasPrefix("._") }
        if let f = projects.first { openProject(at: f); if clips.isEmpty { return } }
        if clips.count == 1 { importClip(clips[0]) } else if clips.count > 1 { importClips(clips) }
    }

    func chooseImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie, .audio]
        panel.allowsMultipleSelection = true
        panel.message = "Choose one clip, or every clip of a shoot (a sound recorder's files sync to the cameras)"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        importClips(panel.urls)
    }

    func chooseAdd() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie, .audio]
        panel.allowsMultipleSelection = true
        panel.message = "Add clips to this project (a sound recorder's files sync to the cameras)"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        addClips(panel.urls)
    }

    /// A project is opened by picking its folder (or its project file).
    func chooseOpen() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.json, .folder]
        panel.prompt = "Open"
        panel.message = "Choose a project folder"
        panel.directoryURL = URL(fileURLWithPath: Self.projectsRoot)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let f = Self.projectFile(in: url) else { errorMessage = "\(url.lastPathComponent) isn't a Bang On Editor project (no project.json in it)."; return }
        openProject(at: f)
    }

    // MARK: - Keyboard

    private func installKeys() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            // Leave typing in text fields alone.
            if let r = NSApp.keyWindow?.firstResponder, r is NSTextView { return e }
            let mods = e.modifierFlags.intersection([.command, .option, .control])
            // Premiere's command keys: ⌘K add edit, ⌘C/⌘V copy and paste timeline items, ⌘D default transition.
            if mods == [.command], self.project != nil {
                switch e.charactersIgnoringModifiers?.lowercased() {
                case "k": self.splitAtPlayhead(); return nil
                case "d": self.applyTransition("dissolve"); return nil
                case "c" where self.selectedOverlayID != nil || self.selectedSoundID != nil || self.selectedGraphicID != nil:
                    self.copySelection(); return nil
                case "v" where self.clipboard != nil: self.pasteAtPlayhead(); return nil
                default: break
                }
            }
            if !mods.isEmpty { return e }
            let shift = e.modifierFlags.contains(.shift)
            switch e.keyCode {
            case 49: togglePlay(); return nil                                   // space
            case 123: shift ? seek(currentTime - 1) : step(frames: -1); return nil // ←
            case 124: shift ? seek(currentTime + 1) : step(frames: 1); return nil  // →
            case 126: jumpToEdit(-1); return nil                                // ↑
            case 125: jumpToEdit(1); return nil                                 // ↓
            case 53:                                                            // esc: clear selection
                selectedClipID = nil; selectedOverlayID = nil; selectedGraphicID = nil; selectedSoundID = nil; selectedWords = nil
                tool = .select; return nil
            case 115: seek(0); return nil                                       // home
            case 119: seek(duration); return nil                                // end
            case 51, 117:                                                       // delete
                if selectedSoundID != nil { removeSelectedSound() }
                else if selectedGraphicID != nil { removeSelectedGraphic() }
                else if selectedOverlayID != nil { removeSelectedOverlay() }
                else if selectedWords != nil { removeSelectedWords() } else { deleteSelectedClip() }
                return nil
            default: break
            }
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "j": shuttle(-1); return nil
            case "k": shuttle(0); return nil
            case "l": shuttle(1); return nil
            case "v": tool = .select; status = "Selection tool (V)"; return nil
            case "c": tool = .razor; status = "Razor tool (C): click a clip to cut it"; return nil
            case "s": snapping.toggle(); status = snapping ? "Snapping on (S)" : "Snapping off (S)"; return nil
            case "q": rippleTrim(toPlayhead: true); return nil
            case "w": rippleTrim(toPlayhead: false); return nil
            case "i": markIn = currentTime; if let o = markOut, o <= currentTime { markOut = nil }; return nil
            case "o": markOut = currentTime; if let i = markIn, i >= currentTime { markIn = nil }; return nil
            case "x":                                                            // mark the clip under the playhead
                if let p = project, let loc = p.locate(currentTime) { markIn = clipStarts[loc.index]; markOut = clipStarts[loc.index] + p.clips[loc.index].duration }
                return nil
            case ";", "'": extractMarked(); return nil
            case "\\": zoomToFit(); return nil
            case let c? where c.count == 1 && "123456789".contains(c) && shotHere != nil:   // multicam: angle N for this shot
                switchAngle(Int(c)!); return nil
            case "0" where shotHere != nil: automaticAngleHere(); return nil
            case "m": addMarkerHere(); return nil
            case "=", "+": zoom = min(800, zoom * 1.5); return nil
            case "-": zoom = max(4, zoom / 1.5); return nil
            default: return e
            }
        }
    }
}
