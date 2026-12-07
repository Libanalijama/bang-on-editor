import AVFoundation
import CoreImage
import XCTest
@testable import CutEngine

/// Stage 11: effects on B-roll, transitions, the editor's own sounds, stock steps and graphics' missing files.
final class ToolsTests: XCTestCase {
    let asset = MediaAsset(id: "a", path: "/tmp/a.mov", duration: 20, fpsNum: 25, fpsDen: 1,
                           width: 1920, height: 1080, hasAudio: true, startTimecodeFrames: nil, startTimecode: nil)

    func pixel(_ img: CIImage) -> [Int] {
        var px = [UInt8](repeating: 0, count: 4)
        GradingCompositor.context.render(img, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 4, y: 4, width: 1, height: 1),
                                         format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return px.prefix(3).map(Int.init)
    }
    let red = CIImage(color: CIColor(red: 0.8, green: 0.2, blue: 0.2)).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))

    func testBlackAndWhiteAndFlickerLooks() {
        let bw = pixel(ClipEffect.apply(red, "bw", t: 0))
        XCTAssertLessThan(abs(bw[0] - bw[2]), 4, "grey: \(bw)")
        // Flicker is black and white, changes over time, and is the same every time it's rendered.
        let a = pixel(ClipEffect.apply(red, "flicker", t: 0.0)), b = pixel(ClipEffect.apply(red, "flicker", t: 0.5))
        XCTAssertLessThan(abs(a[0] - a[2]), 12)
        XCTAssertEqual(a, pixel(ClipEffect.apply(red, "flicker", t: 0.0)))
        let frames = (0..<24).map { pixel(ClipEffect.apply(red, "flicker", t: Double($0) / 12))[1] }
        XCTAssertGreaterThan(frames.max()! - frames.min()!, 20, "brightness jumps: \(frames), \(b)")
    }

    func testTransitionsOnlyInsideTheirWindow() {
        let list = [(at: 2.0, kind: "flash", duration: 0.4)]
        XCTAssertEqual(pixel(ClipEffect.transition(red, at: 1.0, list)), pixel(red))
        XCTAssertGreaterThan(pixel(ClipEffect.transition(red, at: 2.0, list))[1], 240, "white at the moment itself")
        let g = pixel(ClipEffect.transition(red, at: 2.0, [(at: 2.0, kind: "glitch", duration: 0.4)]))
        XCTAssertNotEqual(g, pixel(red))
    }

    func project() -> (Project, [String: MediaAnalysis]) {
        var p = Project(name: "t", media: [asset], clips: [Clip(assetId: "a", srcIn: 0, srcOut: 10)], removed: [], pacing: .tight)
        p.broll = []
        let words = (0..<10).map { Word(text: "w\($0)", start: Double($0), end: Double($0) + 0.8) }
        let an = MediaAnalysis(assetId: "a", envelope: [Float](repeating: -25, count: 1000), hop: 0.01, noiseFloorDb: -74, speechLevelDb: -25,
                               thresholdDb: -55, speech: [TimeSpan(0, 10)], words: words)
        return (p, ["a": an])
    }

    func testTransitionStepsAndTheirPlace() throws {
        var (p, an) = project()
        let ops = try JSONDecoder().decode([EditAgent.Operation].self, from: Data(#"[{"op":"transition","index":3,"style":"whip"},{"op":"transition","index":5,"style":"spin"}]"#.utf8))
        let out = EditAgent.apply(ops, to: p, analyses: an)
        p = out.project
        XCTAssertEqual(p.transitions.count, 1)
        XCTAssertEqual(out.rejected.count, 1, "unknown kind refused")
        XCTAssertEqual(p.placedTransitions.first?.at ?? -1, 3, accuracy: 0.01)
        // Survives saving.
        let back = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back.transitions, p.transitions)
    }

    func testStockWithoutDownloadIsReportedNotSilent() throws {
        let (p, an) = project()
        let ops = try JSONDecoder().decode([EditAgent.Operation].self, from: Data(#"[{"op":"stock","query":"robot arm","from":2,"to":4}]"#.utf8))
        let out = EditAgent.apply(ops, to: p, analyses: an)
        XCTAssertTrue(out.project.overlays.isEmpty)
        XCTAssertEqual(out.rejected.count, 1)
    }

    func testBrollByIdWithEffect() throws {
        var (p, an) = project()
        let b = MediaAsset(id: "b", path: "/tmp/b.mov", duration: 8, fpsNum: 25, fpsDen: 1, width: 1920, height: 1080,
                           hasAudio: false, startTimecodeFrames: nil, startTimecode: nil)
        Stock.attach([b], to: &p)
        XCTAssertFalse(p.storyOrder.contains { $0.id == "b" }, "stock is B-roll, not story")
        let ops = try JSONDecoder().decode([EditAgent.Operation].self, from: Data(#"[{"op":"broll","asset":"b","from":2,"to":4,"effect":"flicker"},{"op":"effect","id":"b1","effect":"sepia"}]"#.utf8))
        let out = EditAgent.apply(ops, to: p, analyses: an)
        XCTAssertEqual(out.project.overlays.first?.effect, "sepia", "\(out.rejected)")
    }

    func testOwnPackFirstForPops() {
        let pack = SoundLibrary.packFolder
        let lib = SoundLibrary(entries: [.init(path: "/x/Downloads/Pop Pack.wav", duration: 1.1, kind: "pop"),
                                         .init(path: pack + "/Pop Boop.wav", duration: 0.2, kind: "pop")])
        XCTAssertEqual(lib.pick("pop", avoiding: [])?.path, pack + "/Pop Boop.wav")
        XCTAssertEqual(SoundLibrary.kind(of: pack + "/Glitch Burst.wav"), "glitch")
        XCTAssertEqual(SoundLibrary.kind(of: pack + "/Camera Shutter Snap.wav"), "camera")
        XCTAssertEqual(SoundLibrary.kind(of: pack + "/Reverse Swell Short.wav"), "reverse")
    }

    func testMissingGraphicAssetsAreCopiedFromTheProject() throws {
        let proj = NSTemporaryDirectory() + "p-\(UUID().uuidString)"
        let g = proj + "/graphics/g1"
        try FileManager.default.createDirectory(atPath: g + "/compositions", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: proj + "/broll", withIntermediateDirectories: true)
        try Data([1]).write(to: URL(fileURLWithPath: proj + "/broll/founder.mp4"))
        try "<video src=\"./assets/founder.mp4\"></video><img src='assets/nothere.png'>".write(toFile: g + "/compositions/a.html", atomically: true, encoding: .utf8)
        try "<html></html>".write(toFile: g + "/index.html", atomically: true, encoding: .utf8)
        XCTAssertEqual(GraphicStudio.fillMissingAssets(g), ["founder.mp4"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: g + "/assets/founder.mp4"))
    }
}

final class LibraryTests: XCTestCase {
    func testLibrarySavesSourceAndPicksByWords() throws {
        let fm = FileManager.default
        let tmp = NSTemporaryDirectory() + "boe-lib-\(UUID().uuidString)"
        let dir = tmp + "/g", root = tmp + "/lib"
        try fm.createDirectory(atPath: dir + "/renders", withIntermediateDirectories: true)
        try "<html>quote</html>".write(toFile: dir + "/index.html", atomically: true, encoding: .utf8)
        try "x".write(toFile: dir + "/renders/v1.mov", atomically: true, encoding: .utf8)
        var g = Graphic(id: "abc123456", label: "Quote bar", brief: "A white quote bar with the line in serif", anchorAsset: "a", anchorSource: 0, duration: 2)
        g.fullFrame = false
        GraphicLibrary.save(dir: dir, graphic: g, root: root)
        let saved = try fm.contentsOfDirectory(atPath: root)
        XCTAssertEqual(saved.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: root + "/" + saved[0] + "/index.html"))
        XCTAssertFalse(fm.fileExists(atPath: root + "/" + saved[0] + "/renders"))
        XCTAssertEqual(GraphicLibrary.pick(for: "a quote from the review", root: root).count, 1)
        XCTAssertEqual(GraphicLibrary.pick(for: "a spinning globe", root: root).count, 0)
        try? fm.removeItem(atPath: tmp)
    }
}

final class ShotcraftTests: XCTestCase {
    func testPicksCardsAndWritesBriefSection() throws {
        guard !Shotcraft.cards().isEmpty else { throw XCTSkip("Shotcraft not installed") }
        let ref = NSTemporaryDirectory() + "boe-sc-\(UUID().uuidString)"
        let note = Shotcraft.prepare(for: "A typewriter title that reveals the words with a marker underline", into: ref)
        XCTAssertTrue(note.contains("Shotcraft motion cards"))
        XCTAssertFalse(Shotcraft.pick(for: "typewriter title reveal").isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ref + "/shotcraft/aesthetic-rules.md"))
        try? FileManager.default.removeItem(atPath: ref)
    }
}

final class PremiereTests: XCTestCase {
    func testClipMovesSurviveAndReorder() {
        let a = Clip(id: "1", assetId: "A", srcIn: 0, srcOut: 2), b = Clip(id: "2", assetId: "A", srcIn: 3, srcOut: 5), c = Clip(id: "3", assetId: "A", srcIn: 6, srcOut: 9)
        // Move the last clip to the front, then the (old) first to the end.
        let moves = [ClipMove(asset: "A", source: 7.5, beforeAsset: "A", beforeSource: 1),
                     ClipMove(asset: "A", source: 1, beforeAsset: nil, beforeSource: nil)]
        XCTAssertEqual(Project.applyMoves([a, b, c], moves).map(\.id), ["3", "2", "1"])
        // A re-cut that trims a clip keeps the move (the pinned moment is still inside).
        var c2 = c; c2.srcIn = 7
        XCTAssertEqual(Project.applyMoves([a, b, c2], [moves[0]]).map(\.id), ["3", "1", "2"])
    }

    func testClipEffectFollowsTheClip() {
        var p = Project(name: "t", media: [], clips: [Clip(id: "1", assetId: "A", srcIn: 0, srcOut: 4)], removed: [], pacing: .tight)
        p.clipFX = [ClipFX(asset: "A", source: 2, effect: "bw")]
        XCTAssertEqual(p.effect(of: p.clips[0]), "bw")
        XCTAssertNil(p.effect(of: Clip(id: "2", assetId: "A", srcIn: 5, srcOut: 6)))
        for n in ClipEffect.names { XCTAssertNotNil(ClipEffect.labels[n]) }
    }

    func testSpeakerBoxShrinksToTheRight() {
        let size = CGSize(width: 1920, height: 1080)
        let img = CIImage(color: .red).cropped(to: CGRect(origin: .zero, size: size))
        XCTAssertEqual(ClipEffect.pip(img, size: size, p: 0).extent, CGRect(origin: .zero, size: size))
        let box = ClipEffect.pip(img, size: size, p: 1).extent
        XCTAssertGreaterThan(box.minX, 1920 * 0.6)
        XCTAssertLessThan(box.width, 1920 * 0.35)
    }
}

final class CardWindowTests: XCTestCase {
    func testTouchingCardsShareOneSpeakerBox() {
        let m = CompositionBuilder.mergeCardWindows([(from: 13.4, to: 17.0), (from: 8.2, to: 13.37), (from: 25, to: 30)])
        XCTAssertEqual(m.count, 2)
        XCTAssertEqual(m[0].from, 8.2, accuracy: 1e-9); XCTAssertEqual(m[0].to, 17.0, accuracy: 1e-9)
        XCTAssertEqual(m[1].from, 25, accuracy: 1e-9)
    }
}


final class RemovalSpanTests: XCTestCase {
    /// "My name is Leban, as you know, and I'm the co-founder": cutting "as you know," must not slide onto
    /// "know, and I'm" because the nearest pauses sit after "you" and after "I'm".
    func testCutStaysOnTheChosenWords() {
        let hop = 0.01
        let speech = [TimeSpan(19.86, 20.79), TimeSpan(20.94, 21.53), TimeSpan(21.78, 23.95)]
        var env = [Float](repeating: -74, count: 2500)
        for s in speech { for i in Int(s.start / hop)..<Int(s.end / hop) { env[i] = -25 } }
        let t: [(String, Double, Double)] = [("My", 19.86, 20.0), ("name", 19.86, 20.05), ("is", 20.05, 20.17), ("Leban,", 20.17, 20.59),
            ("as", 20.59, 20.71), ("you", 20.71, 20.79), ("know,", 20.94, 21.26), ("and", 21.26, 21.46), ("I'm", 21.46, 21.53),
            ("the", 21.75, 21.8), ("co-founder", 21.8, 22.42)]
        let a = MediaAnalysis(assetId: "a", envelope: env, hop: hop, noiseFloorDb: -74, speechLevelDb: -25,
                              thresholdDb: -55, speech: speech, words: t.map { Word(text: $0.0, start: $0.1, end: $0.2) })
        let s = ProjectEditor.removalSpan(a, 4...6, assetDuration: 25)
        XCTAssertLessThanOrEqual(s.start, 20.65, "“as” must be inside the cut")
        XCTAssertGreaterThanOrEqual(s.start, 20.38, "“Leban,” must stay")
        XCTAssertGreaterThanOrEqual(s.end, 21.20, "“know,” must be inside the cut")
        XCTAssertLessThanOrEqual(s.end, 21.36, "“and” must stay")
    }
}

final class StyleMatchTests: XCTestCase {
    func ref(zooms: Bool) -> ReferenceStyle {
        var r = ReferenceStyle(path: "/tmp/ref.mp4", analysedSeconds: 360, cutsPerMinute: 30, medianShot: 2.3, shortShot: 0.9, longShot: 12)
        r.summary = "A screen-share tutorial"; r.graphics = "Hand-drawn whiteboards"; r.punchIns = zooms; r.punchZoom = 1.1
        return r
    }

    func testNoZoomsAddedWhenTheReferenceHasNone() {
        var p = Project(name: "t", media: [], clips: [], removed: [], pacing: .tight)
        p.punches = [Punch(assetId: "a", source: 6, zoom: 1.06)]
        _ = StyleMatch.apply(ref(zooms: false), to: &p, [:])
        XCTAssertEqual(p.punches.count, 1, "the editor's own zooms stay; short reference shots don't add zooms")
    }

    func testOwnHouseStyleIsKept() {
        var p = Project(name: "t", media: [], clips: [], removed: [], pacing: .tight)
        p.brand.style = "Paper cards, one orange accent"
        _ = StyleMatch.apply(ref(zooms: false), to: &p, [:])
        XCTAssertEqual(p.brand.style, "Paper cards, one orange accent")
    }

    func testReferenceLookFillsAnEmptyOrEarlierReferenceStyle() {
        var p = Project(name: "t", media: [], clips: [], removed: [], pacing: .tight)
        _ = StyleMatch.apply(ref(zooms: false), to: &p, [:])
        XCTAssertTrue(p.brand.isFromReference)
        var r2 = ref(zooms: false); r2.path = "/tmp/other.mp4"
        _ = StyleMatch.apply(r2, to: &p, [:])
        XCTAssertTrue(p.brand.style.contains("other.mp4"), "a later reference replaces an earlier reference's look")
    }
}

final class PlayerCopyTests: XCTestCase {
    /// AVPlayerItem copies its video composition; the speaker box, effects and grade must survive the copy,
    /// or the preview shows plain footage while the export is right.
    func testInstructionsSurviveThePlayerItemCopy() {
        let comp = AVMutableComposition()
        _ = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let g = GradedInstruction()
        g.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 600))
        g.pipTracks = [7]; g.pipFrom = 1; g.pipTo = 3
        g.effects = [7: "bw"]; g.graded = [7: "cam"]
        g.transitions = [(at: 1, kind: "dip", duration: 0.4)]
        let vc = AVMutableVideoComposition()
        vc.customVideoCompositorClass = GradingCompositor.self
        vc.frameDuration = CMTime(value: 1, timescale: 30); vc.renderSize = CGSize(width: 64, height: 36)
        vc.instructions = [g]
        let item = AVPlayerItem(asset: comp)
        item.videoComposition = vc
        let back = item.videoComposition?.instructions.first as? GradedInstruction
        XCTAssertNotNil(back, "the instruction must stay a GradedInstruction")
        XCTAssertEqual(back?.pipTracks, [7])
        XCTAssertEqual(back?.pipFrom, 1); XCTAssertEqual(back?.pipTo, 3)
        XCTAssertEqual(back?.effects[7], "bw"); XCTAssertEqual(back?.graded[7], "cam")
        XCTAssertEqual(back?.transitions.count, 1)
    }
}

final class EffectControlsTests: XCTestCase {
    func testKeyframesInterpolateAndHold() {
        var s = MotionParam(100)
        XCTAssertEqual(s.at(3), 100)
        s.toggleAnimation(at: 1)              // stopwatch on: key at 1 s holding 100
        s.set(50, at: 3)                      // a change elsewhere makes a key there
        XCTAssertEqual(s.keys?.count, 2)
        XCTAssertEqual(s.at(0), 100, "held before the first key")
        XCTAssertEqual(s.at(2), 75, accuracy: 1e-9)
        XCTAssertEqual(s.at(9), 50, "held after the last key")
        XCTAssertEqual(s.nextKey(after: 1), 3); XCTAssertEqual(s.previousKey(before: 3), 1)
        s.toggleKey(at: 3); XCTAssertEqual(s.keys?.count, 1)
        s.toggleAnimation(at: 1); XCTAssertNil(s.keys); XCTAssertEqual(s.value, 100)
    }

    func testClipMotionFollowsTheClipAndOldOverlaysDecode() throws {
        let asset = MediaAsset(id: "a", path: "/tmp/a.mov", duration: 20, fpsNum: 25, fpsDen: 1, width: 1920, height: 1080,
                               hasAudio: true, startTimecodeFrames: nil, startTimecode: nil)
        var p = Project(name: "t", media: [asset], clips: [Clip(id: "1", assetId: "a", srcIn: 2, srcOut: 8)], removed: [], pacing: .tight)
        var m = EffectControls(); m.scale = MotionParam(50); m.rotation = MotionParam(10)
        p.setMotion(m, for: p.clips[0])
        p.clips[0].srcIn = 3                                 // trimmed: the motion stays with the clip
        XCTAssertEqual(p.motion(of: p.clips[0])?.scale.value, 50)
        p.setMotion(EffectControls(), for: p.clips[0])       // identity removes it
        XCTAssertNil(p.motion(of: p.clips[0])); XCTAssertTrue(p.clipMotion.isEmpty)
        // A project saved before tracks and motion existed still opens, its B-roll on V2.
        let json = #"{"id":"o","assetId":"b","srcIn":0,"duration":3,"anchorAsset":"a","anchorSource":4}"#
        if let o = try? JSONDecoder().decode(Overlay.self, from: Data(json.utf8)) {
            XCTAssertEqual(o.videoTrack, 2); XCTAssertNil(o.motion)
        }
    }

    func testPremiereGetsBasicMotionKeyframes() {
        var m = EffectControls()
        m.scale.toggleAnimation(at: 2); m.scale.set(150, at: 4)
        m.x = MotionParam(0.25)
        let xml = PremiereXML.controls(m, src0: 2, frames: 100, fr: { Int(($0 * 25).rounded()) })
        XCTAssertTrue(xml.contains("<name>Basic Motion</name>"))
        XCTAssertTrue(xml.contains("<keyframe><when>0</when><value>100.00</value></keyframe><keyframe><when>50</when><value>150.00</value></keyframe>"))
        XCTAssertTrue(xml.contains("<horiz>0.5000</horiz>"), "a quarter frame right is 0.5 in half-frame units")
        XCTAssertFalse(xml.contains("Opacity"), "untouched opacity isn't written")
        XCTAssertEqual(PremiereXML.controls(EffectControls(), src0: 0, frames: 10, fr: { Int($0) }), "")
    }
}

final class GraphicHoldTests: XCTestCase {
    func testLengthenedGraphicHoldsBeforeItsExit() {
        // A 4.5 s render shown for 9 s, fully on at 3.5 s: plays in, holds 4.5 s, then plays its last second.
        XCTAssertEqual(GraphicHold.renderTime(2, shown: 9, render: 4.5, hold: 3.5), 2)
        XCTAssertEqual(GraphicHold.renderTime(6, shown: 9, render: 4.5, hold: 3.5), 3.5)
        XCTAssertEqual(GraphicHold.renderTime(8.5, shown: 9, render: 4.5, hold: 3.5), 4, accuracy: 1e-9)
        XCTAssertEqual(GraphicHold.renderTime(3, shown: 4, render: 4.5, hold: 3.5), 3, "a shortened one just plays")
    }
}
