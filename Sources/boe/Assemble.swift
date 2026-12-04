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
        files.append(URL(fileURLWithPath: args[i]).standardizedFileURL.path); i += 1  // absolute, so the app finds it
    }
    let sema = DispatchSemaphore(value: 0)
    Task {
        let t0 = Date()
        let analyzer = Analyzer(projectDir: dir)
        analyzer.useAI = useAI
        var media: [MediaAsset] = [], analyses: [String: MediaAnalysis] = [:], findings: [String: [FlubDetector.Finding]] = [:]
        for (k, f) in files.enumerated() {
            FileHandle.standardError.write("… clip \(k + 1) of \(files.count): \((f as NSString).lastPathComponent)\n".data(using: .utf8)!)
            do {
                let out = try await analyzer.analyze(path: f, pacing: pacing)
                media.append(out.asset); analyses[out.asset.id] = out.analysis; findings[out.asset.id] = out.flubs.findings
            } catch { print("SKIP   \(f): \(error.localizedDescription)") }
        }
        guard !media.isEmpty else { print("nothing to assemble"); exit(1) }
        var p = Project(name: (dir as NSString).lastPathComponent, media: media, clips: [], removed: [], pacing: pacing)
        p.findings = findings
        p.order = ProjectEditor.defaultOrder(media)
        p.excluded = Set(MediaCheck.mismatched(media, order: p.order).map(\.id))
        ProjectEditor.matchTakes(&p, analyses)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        try? enc.encode(p).write(to: URL(fileURLWithPath: dir + "/project.json"))

        let num = Dictionary(uniqueKeysWithValues: p.media.enumerated().map { ($1.id, $0 + 1) })
        print("CLIPS (story order):")
        for m in p.storyOrder { print("   \(num[m.id]!). \(m.fileName)  TC \(m.startTimecode ?? "none")  \(String(format: "%.1fs", m.duration))") }
        for id in p.excluded { let m = p.asset(id)!; print("   LEFT OUT \(num[id]!). \(m.fileName): \(MediaCheck.why(m, against: p.storyOrder.first) ?? "left out")") }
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
            print(String(format: "   clip %d %@–%@  %5.2fs  %@", num[c.assetId]!, formatTime(c.srcIn), formatTime(c.srcOut), c.duration,
                         String(w.map(\.text).joined(separator: " ").prefix(90))))
        }
        printCheck(p, analyses)
        print(String(format: "TOTAL %.1fs", Date().timeIntervalSince(t0)))
        sema.signal()
    }
    sema.wait()
}
