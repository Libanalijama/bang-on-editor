import CutEngine
import Foundation

/// boe assemble <project dir> <clip> <clip> … [--pacing tight]
/// Analyses each clip (cached), orders them by camera timecode, leaves out clips that don't match the first
/// one's shape and frame rate, matches takes across clips and writes one project.json for the whole lot.
func runAssemble(_ args: [String]) {
    guard args.count >= 4 else { print("usage: boe assemble <project dir> <clip> <clip> … [--pacing p] [--no-ai]"); exit(2) }
    let dir = args[2]
    var files: [String] = []
    var i = 3
    var pacing = Pacing.tight
    var useAI = true
    while i < args.count {
        if args[i] == "--pacing", i + 1 < args.count { pacing = Pacing(rawValue: args[i + 1]) ?? .tight; i += 2; continue }
        if args[i] == "--no-ai" { useAI = false; i += 1; continue }
        if !(args[i] as NSString).lastPathComponent.hasPrefix("._") { files.append(URL(fileURLWithPath: args[i]).standardizedFileURL.path) }; i += 1  // absolute, so the app finds it
    }
    let sema = DispatchSemaphore(value: 0)
    Task {
        let t0 = Date()
        let analyzer = Analyzer(projectDir: dir)
        analyzer.useAI = useAI
        var media: [MediaAsset] = [], analyses: [String: MediaAnalysis] = [:], findings: [String: [FlubDetector.Finding]] = [:]
        func note(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
        // 1. Measure every clip's sound (fast), 2. find cameras that filmed the same moment,
        // 3. transcribe only what the edit is cut from (not the extra angles).
        for (k, f) in files.enumerated() {
            note("… sound \(k + 1) of \(files.count): \((f as NSString).lastPathComponent)")
            do {
                let out = try await analyzer.analyze(path: f, pacing: pacing, transcribe: false)
                media.append(out.asset); analyses[out.asset.id] = out.analysis
            } catch { print("SKIP   \(f): \(error.localizedDescription)") }
        }
        guard !media.isEmpty else { print("nothing to assemble"); exit(1) }
        let ts = Date()
        let groups = Multicam.findGroups(media, analyses, wav: { analyzer.samples($0) })
        let syncSecs = Date().timeIntervalSince(ts)
        let angleOnly = Set(groups.flatMap { g in g.angles.map(\.assetId).filter { $0 != g.audio } })
        for (k, m) in media.enumerated() where !angleOnly.contains(m.id) {
            note("… transcribing \(k + 1) of \(media.count): \(m.fileName)")
            let out = try! await analyzer.analyze(path: m.path, pacing: pacing, transcribe: true)
            analyses[m.id] = out.analysis; findings[m.id] = out.flubs.findings
        }
        var p = Project(name: (dir as NSString).lastPathComponent, media: media, clips: [], removed: [], pacing: pacing)
        p.findings = findings
        p.multicam = groups
        let tf = Date()
        Multicam.prepare(&p, analyses, analyzer: analyzer, progress: note)
        let faceSecs = Date().timeIntervalSince(tf)
        p.order = ProjectEditor.defaultOrder(media)
        p.excluded = Set(MediaCheck.mismatched(media, order: p.order).map(\.id))
        ProjectEditor.matchTakes(&p, analyses)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        try? enc.encode(p).write(to: URL(fileURLWithPath: dir + "/project.json"))

        let num = Dictionary(uniqueKeysWithValues: p.media.enumerated().map { ($1.id, $0 + 1) })
        print("CLIPS (story order):")
        for m in p.storyOrder { print("   \(num[m.id]!). \(m.fileName)  TC \(m.startTimecode ?? "none")  \(String(format: "%.1fs", m.duration))") }
        for id in p.excluded { let m = p.asset(id)!; print("   LEFT OUT \(num[id]!). \(m.fileName): \(MediaCheck.why(m, against: p.storyOrder.first) ?? "left out")") }
        print(String(format: "MULTICAM (%d groups; sync %.1fs, faces %.1fs):", p.multicam.count, syncSecs, faceSecs))
        for g in p.multicam {
            print("   sound from clip \(num[g.audio]!) · \(g.auto.count) automatic angle cuts · \(g.overrides.count) yours")
            for a in g.angles {
                print(String(format: "      angle %d = clip %d %@  offset %+.3fs  match %.2f  people %d", g.number(a.assetId)!, num[a.assetId]!,
                             p.asset(a.assetId)!.fileName, a.offset, a.score, g.people[a.assetId] ?? -1))
            }
        }
        print("TAKE GROUPS (\(p.takeGroups.count)):")
        for g in p.takeGroups {
            print("   “\(g.text.prefix(70))” → take \(g.chosen + 1) of \(g.takes.count) (clip \(num[g.takes[g.chosen].assetId]!)) — \(g.reason)")
            for (k, t) in g.takes.enumerated() {
                let w = analyses[t.assetId]!.words
                print("        \(k + 1). clip \(num[t.assetId]!) [\(t.from)-\(t.to)] “\(w[t.from...t.to].map(\.text).joined(separator: " ").prefix(70))”")
            }
        }
        print("TIMELINE (\(p.clips.count) pieces, \(String(format: "%.1fs", p.duration))):")
        for c in p.clips {
            let w = analyses[c.assetId]!.words.filter { ($0.start + $0.end) / 2 >= c.srcIn && ($0.start + $0.end) / 2 < c.srcOut }
            let ang = p.group(of: c.assetId).flatMap { $0.number(c.videoAsset) }.map { " angle \($0)" } ?? ""
            print(String(format: "   clip %d%@ %@–%@  %5.2fs  %@", num[c.assetId]!, ang, formatTime(c.srcIn), formatTime(c.srcOut), c.duration,
                         String(w.map(\.text).joined(separator: " ").prefix(90))))
        }
        printCheck(p, analyses)
        print(String(format: "TOTAL %.1fs", Date().timeIntervalSince(t0)))
        sema.signal()
    }
    sema.wait()
}
