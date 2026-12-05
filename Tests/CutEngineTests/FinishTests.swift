import AVFoundation
import CoreImage
import XCTest
@testable import CutEngine

/// Stage 10: subtitles, grade, Premiere XML, the sound library and the bounce check.
final class FinishTests: XCTestCase {
    let asset = MediaAsset(id: "a", path: "/tmp/a b.mov", duration: 20, fpsNum: 25, fpsDen: 1,
                           width: 1920, height: 1080, hasAudio: true, startTimecodeFrames: nil, startTimecode: nil)

    func project() -> Project {
        var p = Project(name: "t", media: [asset], clips: [], removed: [], pacing: .tight)
        p.clips = [Clip(assetId: "a", srcIn: 1, srcOut: 5), Clip(assetId: "a", srcIn: 8, srcOut: 10)]
        return p
    }

    func testWordFixesKeepPunctuationAndCase() {
        var p = project()
        p.wordFixes = ["raphae": "Raphael"]
        XCTAssertEqual(p.fixWord("Raphae,"), "Raphael,")
        XCTAssertEqual(p.fixWord("RAPHAE"), "Raphael")
        XCTAssertEqual(p.fixWord("Raphaela"), "Raphaela", "whole words only")
    }

    func testOldProjectsDecodeWithoutTheNewFields() throws {
        let data = try JSONEncoder().encode(project())
        var o = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        o["subtitles"] = nil; o["grade"] = nil; o["wordFixes"] = nil
        let p = try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: o))
        XCTAssertNil(p.subtitles)
        XCTAssertFalse(p.grade.isActive)
    }

    func testLooksAndGradeChangeThePicture() {
        XCTAssertNil(ColorGrade.look("nonsense"))
        XCTAssertFalse(ColorGrade.look("none")!.isActive)
        let warm = ColorGrade.look("warm")!
        XCTAssertTrue(warm.isActive)
        // A mid grey gets warmer: more red than blue.
        let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        var px = [UInt8](repeating: 0, count: 4)
        GradingCompositor.context.render(warm.apply(grey, asset: nil), toBitmap: &px, rowBytes: 4,
                                         bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        XCTAssertGreaterThan(Int(px[0]), Int(px[2]) + 5)
    }

    func testCubeLUTParses() throws {
        let path = NSTemporaryDirectory() + "id.cube"
        var s = "LUT_3D_SIZE 2\n"
        for b in 0..<2 { for g in 0..<2 { for r in 0..<2 { s += "\(r) \(g) \(b)\n" } } }
        try s.write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(LUT.load(path)?.size, 2)
    }

    func testPremiereXMLHasTheCutWithRelinkablePaths() throws {
        let x = PremiereXML.xml(project())
        XCTAssertTrue(x.contains("<xmeml version=\"4\">"))
        XCTAssertEqual(x.components(separatedBy: "<clipitem").count - 1, 4, "two picture and two sound clips")
        XCTAssertTrue(x.contains("file://localhost/tmp/a%20b.mov"))
        XCTAssertTrue(x.contains("<start>100</start><end>150</end><in>200</in><out>250</out>"), "second clip at 4 s, from 8 s, at 25 fps")
        // Well-formed.
        _ = try XMLDocument(xmlString: x)
    }

    func testSoundKindsFromNames() {
        XCTAssertEqual(SoundLibrary.kind(of: "/x/Nikko/Whooshs/Air 3.wav"), "whoosh")
        XCTAssertEqual(SoundLibrary.kind(of: "/x/AskLibz SFX/Impact/thing.wav"), "impact")
        XCTAssertEqual(SoundLibrary.kind(of: "/x/Downloads/Cinematic Riser 2.mp3"), "riser")
        XCTAssertNil(SoundLibrary.kind(of: "/x/Downloads/guitar loop.wav"), "no 'ui' inside 'guitar'")
    }

    func testBouncyEntranceIsCaughtSmoothOneIsNot() {
        func track(_ size: (Double) -> Double) -> [Motion.Sample] {
            (0..<60).map { i in let t = Double(i) / 30, w = size(t); return Motion.Sample(t: t, area: w * w, cx: 0.5, cy: 0.5, w: w, h: w) }
        }
        // back.out: grows to 115% at 0.3 s, settles to 100% by 0.45 s.
        let bouncy = track { t in t < 0.3 ? 0.3 * 1.15 * t / 0.3 : t < 0.45 ? 0.3 * (1.15 - 0.15 * (t - 0.3) / 0.15) : 0.3 }
        let smooth = track { t in t < 0.5 ? 0.3 * (1 - pow(1 - t / 0.5, 3)) : 0.3 }
        XCTAssertEqual(Motion.overshoots(bouncy).count, 1)
        XCTAssertTrue(Motion.overshoots(smooth).isEmpty)
    }

    func testBouncyEasesFoundInFilesUnlessAsked() throws {
        let dir = NSTemporaryDirectory() + "g-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "<script>tl.from('#t',{scale:0,ease:'back.out(3)'})</script>".write(toFile: dir + "/index.html", atomically: true, encoding: .utf8)
        XCTAssertFalse(Motion.bouncyEases(in: dir, brief: "a calm title").isEmpty)
        XCTAssertTrue(Motion.bouncyEases(in: dir, brief: "a playful bouncy sticker").isEmpty)
    }

    func testInstantTextAndColourChanges() throws {
        let root = NSTemporaryDirectory() + "p-\(UUID().uuidString)"
        let dir = GraphicStudio.folder(root, "g1")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "<style>#t{color:#FFCC00}</style><div id=\"t\">WORK HARD</div><script>var s='WORK HARD'</script>".write(toFile: dir + "/index.html", atomically: true, encoding: .utf8)
        XCTAssertEqual(GraphicStudio.texts(root, "g1"), ["WORK HARD"])
        XCTAssertEqual(GraphicStudio.colors(root, "g1"), ["#FFCC00"])
        XCTAssertTrue(GraphicStudio.replace(root, "g1", text: "WORK HARD", with: "GRAFT"))
        XCTAssertTrue(GraphicStudio.replace(root, "g1", text: "#FFCC00", with: "#FFFFFF"))
        let s = try String(contentsOfFile: dir + "/index.html", encoding: .utf8)
        XCTAssertTrue(s.contains(">GRAFT<") && s.contains("#FFFFFF") && s.contains("'WORK HARD'"), "shown text only; scripts untouched")
    }

    func testLetterSplitWordsEditWhole() throws {
        let root = NSTemporaryDirectory() + "p-\(UUID().uuidString)"
        let dir = GraphicStudio.folder(root, "g1") + "/compositions"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "<div id=\"w\" aria-label=\"GO ON\">\n<span class=\"l\">G</span><span class=\"l\">O</span\n><span class=\"sp\"></span><span class=\"l\">O</span><span class=\"l\">N</span>\n</div><div>TAG</div>".write(toFile: dir + "/a.html", atomically: true, encoding: .utf8)
        XCTAssertEqual(GraphicStudio.texts(root, "g1"), ["GO ON", "TAG"])
        XCTAssertTrue(GraphicStudio.replace(root, "g1", text: "GO ON", with: "UP"))
        let s = try String(contentsOfFile: dir + "/a.html", encoding: .utf8)
        XCTAssertTrue(s.contains("aria-label=\"UP\"><span class=\"l\">U</span><span class=\"l\">P</span></div>"), s)
        // A variable's default text changes too (the runtime shows it in place of the element's own text).
        try "<html data-composition-variables='[{\"id\":\"lead\",\"default\":\"TAG\"}]'></html>".write(toFile: GraphicStudio.folder(root, "g1") + "/index.html", atomically: true, encoding: .utf8)
        XCTAssertTrue(GraphicStudio.replace(root, "g1", text: "TAG", with: "NEW"))
        XCTAssertTrue(try String(contentsOfFile: GraphicStudio.folder(root, "g1") + "/index.html", encoding: .utf8).contains("\"default\":\"NEW\""))
    }

    func testEveryLookKeepsThePicture() {
        let grey = CIImage(color: CIColor(red: 0.6, green: 0.4, blue: 0.3)).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        for name in ["natural", "warm", "cool", "cinematic", "punchy", "moody", "bw"] {
            var px = [UInt8](repeating: 0, count: 4)
            GradingCompositor.context.render(ColorGrade.look(name)!.apply(grey, asset: nil), toBitmap: &px, rowBytes: 4,
                                             bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            XCTAssertGreaterThan(Int(px[0]) + Int(px[1]) + Int(px[2]), 100, "\(name): \(px)")
        }
    }

    func testLibrarySoundsAreCopiedIntoTheProject() throws {
        let lib = NSHomeDirectory() + "/Music/boe-test-\(UUID().uuidString)"
        let proj = NSTemporaryDirectory() + "p-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: lib, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: proj, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: lib) }
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: lib + "/Whoosh 1.wav"))
        var p = project()
        p.soundFiles = [SoundFile(path: lib + "/Whoosh 1.wav", duration: 1)]
        p.sounds = [SoundClip(kind: .sfx, path: lib + "/Whoosh 1.wav", duration: 1, anchorAsset: "a", anchorSource: 2)]
        XCTAssertEqual(SoundLibrary.adopt(&p, projectDir: proj), 1)
        XCTAssertEqual(p.soundFiles[0].path, proj + "/sfx/Whoosh 1.wav")
        XCTAssertEqual(p.sounds[0].path, proj + "/sfx/Whoosh 1.wav")
        XCTAssertTrue(FileManager.default.fileExists(atPath: proj + "/sfx/Whoosh 1.wav"))
    }

    func testSmallContrastIsAnAdjustmentNotAFlatPicture() {
        var ops = [EditAgent.Operation]()
        ops.append(try! JSONDecoder().decode(EditAgent.Operation.self, from: Data(#"{"op":"grade","look":"punchy","contrast":0.05}"#.utf8)))
        let out = EditAgent.apply(ops, to: project(), analyses: [:])
        XCTAssertEqual(out.project.grade.contrast, 1.20, accuracy: 0.001)
    }

    /// B-roll added late in the edit but early in time must not push the later B-roll past the end
    /// (that made AVFoundation refuse the export: "The video could not be composed").
    func testBrollInAnyOrderStaysInPlaceAndExports() async throws {
        let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.fileExists(atPath: $0) }
        try XCTSkipUnless(ffmpeg != nil)
        let path = NSTemporaryDirectory() + "src-\(UUID().uuidString).mov"
        let run = Process(); run.executableURL = URL(fileURLWithPath: ffmpeg!)
        run.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc=size=320x180:rate=25:duration=12", "-pix_fmt", "yuv420p", path]
        try run.run(); run.waitUntilExit()
        let m = MediaAsset(id: "a", path: path, duration: 12, fpsNum: 25, fpsDen: 1, width: 320, height: 180,
                           hasAudio: false, startTimecodeFrames: nil, startTimecode: nil)
        var p = Project(name: "t", media: [m], clips: [Clip(assetId: "a", srcIn: 0, srcOut: 10)], removed: [], pacing: .tight)
        p.overlays = [Overlay(assetId: "a", srcIn: 0, srcOut: 2, anchorAsset: "a", anchorSource: 7),
                      Overlay(assetId: "a", srcIn: 0, srcOut: 4, anchorAsset: "a", anchorSource: 1),
                      Overlay(assetId: "a", srcIn: 0, srcOut: 2, anchorAsset: "a", anchorSource: 4)]   // overlaps the one at 1
        let b = try await CompositionBuilder.build(p)
        for t in b.composition.tracks(withMediaType: .video) where t.timeRange.duration.seconds.isFinite {
            XCTAssertLessThanOrEqual(t.timeRange.end.seconds, 10.01, "track \(t.trackID)")
        }
        let ok = try await b.videoComposition!.isValid(for: b.composition, timeRange: CMTimeRange(start: .zero, duration: b.composition.duration), validationDelegate: nil)
        XCTAssertTrue(ok)
    }
}
