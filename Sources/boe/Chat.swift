import CutEngine
import Foundation

/// boe chat <project.json> "<what you want>" [--select A-B] [--at seconds] [--clip N]
/// Talks to the edit agent exactly as the app does, applies the change, saves project.json and chat.json.
/// "undo" requests pop the CLI's own undo stack (undo.json next to the project).
func runChat(_ args: [String]) {
    func opt(_ n: String) -> String? { args.firstIndex(of: n).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
    guard args.count >= 4 else { print("usage: boe chat <project.json> \"request\" [--select A-B] [--at s]"); exit(2) }
    let path = URL(fileURLWithPath: args[2]).standardizedFileURL.path, request = args[3]
    let dir = (path as NSString).deletingLastPathComponent
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
    guard let d = FileManager.default.contents(atPath: path), var project = try? dec.decode(Project.self, from: d) else {
        print("can't open \(path)"); exit(1)
    }
    var analyses: [String: MediaAnalysis] = [:]
    for m in project.media { if let a = Analyzer(projectDir: dir).loadAnalysis(m) { analyses[m.id] = a } }
    let undoPath = dir + "/undo.json"
    var undoStack = (FileManager.default.contents(atPath: undoPath).flatMap { try? dec.decode([Project].self, from: $0) }) ?? []

    var selection: ClosedRange<Int>?
    if let s = opt("--select") {
        let parts = s.split(separator: "-").compactMap { Int($0) }
        if parts.count == 2 { selection = parts[0]...parts[1] } else if parts.count == 1 { selection = parts[0]...parts[0] }
    }
    let playhead = Double(opt("--at") ?? "0") ?? 0
    var clipID: String?
    if let n = Int(opt("--clip") ?? ""), n >= 1, n <= project.clips.count { clipID = project.clips[n - 1].id }

    // Adds clips as B-roll (pictures to lay over the story): --add-broll a.mp4 --add-broll b.mp4 …
    for (i, a) in args.enumerated() where a == "--add-broll" && i + 1 < args.count {
        let sema = DispatchSemaphore(value: 0)
        var got: MediaAsset?
        Task { got = try? await MediaProbe.probe(path: URL(fileURLWithPath: args[i + 1]).standardizedFileURL.path); sema.signal() }
        sema.wait()
        if let m = got, !project.media.contains(where: { $0.id == m.id }) { project.media.append(m); project.broll.insert(m.id) }
    }
    // Like the app's import: each undescribed B-roll clip gets a one-line description from its frames.
    let undescribed = project.media.filter { project.broll.contains($0.id) && project.brollNotes[$0.id] == nil }
    if !undescribed.isEmpty {
        for (k, v) in BrollNotes.describe(undescribed, projectDir: dir, progress: { print("…", $0) }) { project.brollNotes[k] = v }
    }
    if let snd = opt("--add-sound") {
        // Brings in a music or sound-effect file for Ask to place.
        let path = URL(fileURLWithPath: snd).standardizedFileURL.path
        if let d = Sound.probeDuration(path), !project.soundFiles.contains(where: { $0.path == path }) {
            project.soundFiles.append(SoundFile(path: path, duration: d))
        }
    }
    if let refPath = opt("--reference") {
        // Measures a reference video and matches the edit to it.
        let refFile = URL(fileURLWithPath: refPath).standardizedFileURL.path
        let secs = opt("--reference-seconds").flatMap(Double.init) ?? 360
        let t = Date()
        do {
            var ref = try StyleAnalyzer.analyze(path: refFile, workDir: dir + "/reference-style", seconds: secs) { print("…", $0) }
            // How its text moves, measured frame by frame.
            let sema = DispatchSemaphore(value: 0)
            var ent: [Motion.Entrance] = []
            Task { ent = await Motion.referenceEntrances(refFile, workDir: dir + "/reference-style/motion", seconds: min(secs, 180)); sema.signal() }
            sema.wait()
            ref.entrances = ent
            for e in ent { print("MOTION", e.summary) }
            print(String(format: "REFERENCE %@ (%.0fs read in %.0fs): %@", ref.name, ref.analysedSeconds, Date().timeIntervalSince(t), ref.measured))
            print("LOOK", ref.summary)
            print("CAPTIONS", ref.captions); print("GRAPHICS", ref.graphics); print("COLOR", ref.color); print("MUSIC", ref.music)
            for n in StyleMatch.apply(ref, to: &project, analyses) { print("MATCH  ", n) }
            try enc.encode(project).write(to: URL(fileURLWithPath: path))
        } catch { print("REFERENCE FAILED", error.localizedDescription) }
    }
    var history = EditAgent.loadHistory(projectDir: dir)
    let ctx = EditAgent.Context(project: project, analyses: analyses, playhead: playhead, selection: selection,
                                selectedClipID: clipID, history: history)
    let t0 = Date()
    var answer: EditAgent.Answer
    if let raw = opt("--ops") {
        // Skip the AI: apply these operations directly (for testing the engine).
        let ops = (try? JSONDecoder().decode([EditAgent.Operation].self, from: Data(raw.utf8))) ?? []
        answer = EditAgent.Answer(reply: "(direct)", mode: "apply", operations: ops, question: nil, options: [], provider: "none")
    } else {
        do { answer = try EditAgent.ask(request, context: ctx) } catch { print("AI failed: \(error.localizedDescription)"); exit(1) }
    }
    let secs = Date().timeIntervalSince(t0)
    if CommandLine.arguments.contains("--plan-only") {
        // Shows what the AI would do, without doing it.
        print(String(format: "[%@ · %.1fs · mode %@]", answer.provider, secs, answer.mode))
        print("REPLY  \(answer.reply)")
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        print(String(decoding: try! e.encode(answer.operations), as: UTF8.self))
        exit(0)
    }
    // Stock footage the answer asks for: downloaded and added as B-roll before the steps are applied (as the app does).
    if answer.mode == "apply", answer.operations.contains(where: { $0.op == "stock" || ($0.op == "graphic" && !($0.stock ?? []).isEmpty) }) {
        let sema = DispatchSemaphore(value: 0)
        var prep: (ops: [EditAgent.Operation], media: [MediaAsset], notes: [String]) = (answer.operations, [], [])
        let ops = answer.operations
        Task.detached { prep = await Stock.prepare(ops, projectDir: dir) { print("…", $0) }; sema.signal() }
        sema.wait()
        answer.operations = prep.ops
        Stock.attach(prep.media, to: &project)
        for m in prep.media { print("STOCK  \(m.fileName) (\(String(format: "%.1fs", m.duration)))") }
        for n in prep.notes { print("STOCK FAILED \(n)") }
    }

    history.append(EditAgent.Turn(role: "user", text: request))
    var turn = EditAgent.Turn(role: "editor", text: answer.reply)
    turn.mode = answer.mode
    let before = project.duration
    var jobs: [String] = []
    var matchCams = false
    print(String(format: "[%@ · %.1fs · mode %@]", answer.provider, secs, answer.mode))
    print("REPLY  \(answer.reply)")
    if answer.mode == "apply" {
        let out = EditAgent.apply(answer.operations, to: project, analyses: analyses)
        if out.undo, let prev = undoStack.popLast() {
            project = prev
            turn.applied = ["Undid the last change"]
        } else if EditAgent.isDrastic(before: project, after: out.project) {
            turn.suggested = answer.operations
            turn.text += " (That would cut more than half the edit, so I haven't applied it — say “do it” to go ahead.)"
            print("HELD   drastic change not applied")
        } else if !out.applied.isEmpty {
            undoStack.append(project)
            project = out.project
            if SoundLibrary.adopt(&project, projectDir: dir) > 0 { print("SOUNDS copied into the project's sfx folder") }
            turn.applied = out.applied
            jobs = out.graphicJobs
            matchCams = out.matchCameras
        }
        if let s = out.seekWord { print("SEEK   word \(s) “\(StoryWords(project, analyses).entries[s].word.text)”") }
        for r in out.rejected { print("SKIPPED \(r)") }
    } else if answer.mode == "suggest" {
        turn.suggested = answer.operations
    } else if answer.mode == "ask" {
        turn.question = answer.question
        turn.options = answer.options
        print("ASK    \(answer.question ?? "")  options: \(answer.options)")
    }
    for a in turn.applied { print("DONE   \(a)") }
    if !turn.suggested.isEmpty {
        let preview = EditAgent.apply(turn.suggested, to: project, analyses: analyses)
        for a in preview.applied { print("SUGGEST \(a)") }
        print(String(format: "        would make it %.1fs (now %.1fs)", preview.project.duration, project.duration))
    }
    if !turn.suggested.isEmpty {
        let pv = EditAgent.apply(turn.suggested, to: project, analyses: analyses)
        turn.suggestedPreview = pv.applied
        turn.suggestedDuration = pv.project.duration
    }
    history.append(turn)
    if opt("--ops") == nil { EditAgent.saveHistory(history, projectDir: dir) }
    if !jobs.isEmpty { try? enc.encode(project).write(to: URL(fileURLWithPath: path)) }
    if args.contains("--resume") {
        // Carries on graphics that were queued or cut short (a finished render is adopted, not redesigned).
        jobs += project.graphics.filter { $0.isBusy || $0.status == .failed }.map(\.id).filter { !jobs.contains($0) }
    }
    if project.punches.contains(where: { $0.zoom > 1.001 && $0.cx == 0.5 && $0.cy == 0.4 }) {
        // Aim zooms at the speaker (faces measured once per clip and cached).
        var faces: [String: FaceActivity.Track] = [:]
        let analyzer = Analyzer(projectDir: dir)
        for id in Set(project.clips.map(\.videoAsset)) { if let m = project.asset(id) { faces[id] = try? analyzer.faces(m) } }
        Punches.aim(&project, faces: faces)
        print("AIMED  \(project.punches.filter { $0.cx != 0.5 || $0.cy != 0.4 }.count) zooms at the speaker")
        try? enc.encode(project).write(to: URL(fileURLWithPath: path))
    }
    if matchCams {
        let sema = DispatchSemaphore(value: 0), snap = project
        var cams: [String: ColorGrade.CameraMatch] = [:]
        Task { cams = await CameraMatcher.match(snap); sema.signal() }
        sema.wait()
        project.grade.cameras = cams
        for (id, m) in cams { print(String(format: "CAMERA %@: gains %.2f %.2f %.2f, exposure %+.2f", project.asset(id)?.fileName ?? id, m.r, m.g, m.b, m.exposure)) }
        try? enc.encode(project).write(to: URL(fileURLWithPath: path))
    }
    if !jobs.isEmpty {
        // Graphics are designed in parallel (three at a time); each takes minutes (design agent, review, render).
        let sema = DispatchSemaphore(value: 0)
        let snapshot = project, t = Date()
        var results: [Graphic] = []
        Task {
            results = await withTaskGroup(of: Graphic.self) { group in
                for id in jobs {
                    guard let g = snapshot.graphics.first(where: { $0.id == id }) else { continue }
                    group.addTask {
                        var r = g
                        do {
                            r = try await GraphicStudio.design(g, project: snapshot, analyses: analyses, projectDir: dir) { step in
                                print(String(format: "  [%3.0fs] %@: %@", Date().timeIntervalSince(t), g.label, step)); fflush(stdout)
                            }
                        } catch { r.status = .failed; r.message = error.localizedDescription }
                        return r
                    }
                }
                var out: [Graphic] = []
                for await r in group {
                    out.append(r)
                    // Saved as each one lands, so a later failure loses nothing.
                    if let i = project.graphics.firstIndex(where: { $0.id == r.id }) { project.graphics[i] = r }
                    try? enc.encode(project).write(to: URL(fileURLWithPath: path), options: .atomic)
                    print(String(format: "  [%3.0fs] %@: %@", Date().timeIntervalSince(t), r.label, r.status.rawValue)); fflush(stdout)
                }
                return out
            }
            sema.signal()
        }
        sema.wait()
        for result in results {
            if let i = project.graphics.firstIndex(where: { $0.id == result.id }) { project.graphics[i] = result }
            print(String(format: "GRAPHIC %@ %@: %@", result.label, result.status.rawValue, result.message ?? ""))
            if let m = result.movie { print("        \(m)") }
        }
        print(String(format: "GRAPHICS done in %.0fs", Date().timeIntervalSince(t)))
        try? enc.encode(project).write(to: URL(fileURLWithPath: path))
    }
    if let out = opt("--export") {
        // Graphics changed by hand (text, colours) are rendered again first.
        for (i, g) in project.graphics.enumerated() where g.needsRender == true {
            let sema = DispatchSemaphore(value: 0), gg = g
            var r = g
            Task { do { r = try await GraphicStudio.rerender(gg, projectDir: dir) } catch { print("RERENDER FAILED", gg.label, error.localizedDescription) }; sema.signal() }
            sema.wait()
            project.graphics[i] = r
            print("RERENDERED \(r.label) v\(r.version)")
        }
        // Renders the edit (movie + OTIO) to check what the timeline really plays.
        let sema = DispatchSemaphore(value: 0)
        let proj0 = project
        Task {
            do {
                let proj = await GraphicStudio.measureFullFrames(proj0) ?? proj0
                let cues = Captions.subtitleCues(proj, analyses)
                let note = try await Exporter.exportMovie(proj, to: out, preset: .h264High, speech: Sound.speech(proj, analyses), subtitles: cues) { _ in }
                GraphicLibrary.keep(proj, projectDir: dir)
                let stem = (out as NSString).deletingPathExtension
                try Exporter.writeOTIO(proj, to: stem + ".otio")
                try PremiereXML.write(proj, to: stem + ".xml")
                try Captions.srt(cues).write(toFile: stem + ".srt", atomically: true, encoding: .utf8)
                print("EXPORTED \(out) (+ .otio, Premiere .xml, .srt)\(note.map { " — " + $0 } ?? "")")
            } catch { print("EXPORT FAILED \(error.localizedDescription)") }
            sema.signal()
        }
        sema.wait()
    }  // engine tests leave the conversation alone
    try? enc.encode(undoStack.suffix(50)).write(to: URL(fileURLWithPath: undoPath))
    try? enc.encode(project).write(to: URL(fileURLWithPath: path))
    print(String(format: "EDIT   %.2fs → %.2fs, %d clips", before, project.duration, project.clips.count))
    printCheck(project, analyses)
}

/// The edit check for every clip in the project.
func printCheck(_ p: Project, _ an: [String: MediaAnalysis]) {
    for m in p.media {
        guard let a = an[m.id] else { continue }
        let mine = p.clips.filter { $0.assetId == m.id }
        guard !mine.isEmpty else { continue }
        let c = EditCheck.check(clips: mine, analysis: a, duration: m.duration)
        print("CHECK  \(m.fileName): " + c.description.replacingOccurrences(of: "\n", with: " | ").replacingOccurrences(of: "Longest.*", with: "", options: .regularExpression))
    }
}
