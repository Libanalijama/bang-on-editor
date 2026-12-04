import CutEngine
import Foundation

// boe — command-line access to the same engine the app uses, for testing on real footage.
//   boe analyze <video> [--project dir] [--pacing natural|tight|punchy] [--no-ai] [--fresh]
//   boe export <video> <out.mov|out.mp4> [--project dir] [--pacing ...] [--master]

let args = CommandLine.arguments
if args.count > 1 && args[1] == "chat" { runChat(args); exit(0) }
if args.count > 1 && args[1] == "assemble" { runAssemble(args); exit(0) }
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func flag(_ name: String) -> Bool { args.contains(name) }

guard args.count >= 3 else {
    print("usage: boe analyze <video> [--project dir] [--pacing natural|tight|punchy] [--no-ai] [--fresh]\n       boe export <video> <out> [--master]")
    exit(2)
}
let cmd = args[1]
let video = args[2]
let projectDir = opt("--project") ?? FileManager.default.currentDirectoryPath + "/boe-project"
let pacing = Pacing(rawValue: opt("--pacing") ?? "tight") ?? .tight

let analyzer = Analyzer(projectDir: projectDir)
analyzer.useAI = !flag("--no-ai")
analyzer.progress = { FileHandle.standardError.write("… \($0.rawValue)\n".data(using: .utf8)!) }

let sema = DispatchSemaphore(value: 0)
Task {
    do {
        let t0 = Date()
        let out = try await analyzer.analyze(path: video, pacing: pacing, reuseCache: !flag("--fresh"))
        let a = out.asset
        print("FILE  \(a.fileName)  \(a.width)x\(a.height) @ \(String(format: "%.3f", a.fps)) fps  \(String(format: "%.2f", a.duration))s  TC \(a.startTimecode ?? "none")")
        print(String(format: "AUDIO floor %.1f dB · speech %.1f dB · threshold %.1f dB · %d sound spans · %d words",
                     out.analysis.noiseFloorDb, out.analysis.speechLevelDb, out.analysis.thresholdDb,
                     out.analysis.speech.count, out.analysis.words.count))
        print("FLUBS via \(out.flubs.provider ?? "rules only")\(out.flubs.aiError.map { " (AI: \($0))" } ?? "")")
        for f in out.flubs.findings {
            let text = out.analysis.words[f.from...f.to].map(\.text).joined(separator: " ")
            print("   \(f.reason.label): [\(f.from)-\(f.to)] “\(text)” — \(f.note)")
        }
        print("REMOVED (\(out.plan.removed.count)):")
        for r in out.plan.removed {
            print(String(format: "   %@–%@  %5.2fs  %@  %@", formatTime(r.span.start), formatTime(r.span.end), r.span.duration, r.reason.label, r.note))
        }
        print("KEPT (\(out.plan.clips.count) clips):")
        for c in out.plan.clips {
            let text = out.analysis.words.filter { ($0.start + $0.end) / 2 >= c.srcIn && ($0.start + $0.end) / 2 < c.srcOut }.map(\.text).joined(separator: " ")
            print(String(format: "   %@–%@  %5.2fs  %@", formatTime(c.srcIn), formatTime(c.srcOut), c.duration, text))
        }
        print("HARD JOINS (cut inside continuous speech): \(out.plan.hardJoins.map { formatTime($0) })")
        print("CHECK\n" + EditCheck.check(clips: out.plan.clips, analysis: out.analysis, duration: a.duration).description)
        print("TIMINGS " + out.timings.sorted { $0.key < $1.key }.map { String(format: "%@ %.1fs", $0.key, $0.value) }.joined(separator: " · ")
              + String(format: " · total %.1fs", Date().timeIntervalSince(t0)))

        if cmd == "export" {
            guard args.count >= 4 else { print("export needs an output path"); exit(2) }
            let dest = args[3]
            var project = Project(name: a.fileName, media: [a], clips: out.plan.clips, removed: out.plan.removed, pacing: pacing)
            project.notes.append("exported by boe")
            let e0 = Date()
            try await Exporter.exportMovie(project, to: dest, preset: flag("--master") ? .proResMaster : .hevcHigh) { p in
                FileHandle.standardError.write(String(format: "\rexport %3.0f%%", p * 100).data(using: .utf8)!)
            }
            print(String(format: "\nEXPORTED %@ in %.1fs", dest, Date().timeIntervalSince(e0)))
            let otio = (dest as NSString).deletingPathExtension + ".otio"
            try Exporter.writeOTIO(project, to: otio)
            print("TIMELINE \(otio)")
        }
    } catch {
        print("ERROR: \(error.localizedDescription) \((error as NSError).domain) \((error as NSError).code) \((error as NSError).userInfo)")
        exit(1)
    }
    sema.signal()
}
sema.wait()
