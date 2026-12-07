import XCTest
@testable import CutEngine

/// Several cameras on one conversation: syncing by sound, choosing angles, and keeping the sound whole.
final class MulticamTests: XCTestCase {
    /// A "conversation" loudness envelope: random bursts of speech and pauses (10 ms hop).
    func conversation(seconds: Double, seed: UInt64) -> [Float] {
        var rng = seed
        func next() -> Double { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return Double(rng >> 11) / Double(1 << 53) }
        var env: [Float] = []
        while Double(env.count) * 0.01 < seconds {
            let talk = Int(30 + next() * 250), pause = Int(10 + next() * 90)
            for _ in 0..<talk { env.append(Float(-30 + next() * 12)) }
            for _ in 0..<pause { env.append(Float(-70 + next() * 4)) }
        }
        return Array(env.prefix(Int(seconds * 100)))
    }

    func analysis(_ id: String, _ env: [Float], words: [Word] = []) -> MediaAnalysis {
        MediaAnalysis(assetId: id, envelope: env, hop: 0.01, noiseFloorDb: -72, speechLevelDb: -24, thresholdDb: -55,
                      speech: [], words: words)
    }

    func asset(_ id: String, _ d: Double) -> MediaAsset {
        MediaAsset(id: id, path: "/tmp/\(id).mov", duration: d, fpsNum: 25, fpsDen: 1, width: 1280, height: 720,
                   hasAudio: true, startTimecodeFrames: nil, startTimecode: nil)
    }

    func testSyncFindsTheOffsetBetweenTwoCameras() {
        // Camera B started 37.42 s after camera A, and its mic is quieter and noisier.
        let room = conversation(seconds: 300, seed: 7)
        let a = Array(room.prefix(24000))
        let b = room.dropFirst(3742).prefix(20000).enumerated().map { i, v in v - 6 + Float((i * 7919) % 13) * 0.3 }
        let s = Multicam.sync(master: analysis("a", a), angle: analysis("b", Array(b)))!
        XCTAssertEqual(s.offset, 37.42, accuracy: 0.011)
        XCTAssertTrue(s.confident, "score \(s.score) ratio \(s.peakRatio)")
    }

    func testDifferentConversationsDontSync() {
        let a = conversation(seconds: 120, seed: 1), b = conversation(seconds: 120, seed: 2)
        if let s = Multicam.sync(master: analysis("a", a), angle: analysis("b", b)) {
            XCTAssertFalse(s.confident, "score \(s.score) ratio \(s.peakRatio)")
        }
    }

    func testGroupsFoundAndExtraAngleLeavesTheStoryOrder() {
        let room = conversation(seconds: 200, seed: 3)
        let an = ["a": analysis("a", Array(room.prefix(15000))), "b": analysis("b", Array(room.dropFirst(1000).prefix(15000))),
                  "c": analysis("c", conversation(seconds: 150, seed: 9))]
        let media = [asset("a", 150), asset("b", 150), asset("c", 150)]
        let groups = Multicam.findGroups(media, an)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(Set(groups[0].angles.map(\.assetId)), ["a", "b"])
        var p = Project(name: "t", media: media, clips: [], removed: [], pacing: .tight)
        p.multicam = groups
        let other = groups[0].audio == "a" ? "b" : "a"
        XCTAssertEqual(p.storyOrder.map(\.id).sorted(), [groups[0].audio, "c"].sorted(), "the extra angle isn't a clip of its own")
        XCTAssertNotNil(p.group(of: other))
    }

    /// Angle changes split the edit's pieces but never touch the sound; short shots are absorbed.
    func testAnglesSplitPicturesNotSound() {
        var g = MulticamGroup(id: "g", audio: "a", angles: [Angle(assetId: "a", offset: 0, score: 1), Angle(assetId: "b", offset: 2, score: 0.9)])
        g.auto = [AngleCut(at: 0, angle: "a"), AngleCut(at: 5, angle: "b"), AngleCut(at: 5.5, angle: "a"), AngleCut(at: 9.85, angle: "b")]
        var p = Project(name: "t", media: [asset("a", 20), asset("b", 20)], clips: [], removed: [], pacing: .tight)
        p.multicam = [g]
        let clips = Multicam.apply([Clip(assetId: "a", srcIn: 1, srcOut: 10), Clip(assetId: "a", srcIn: 12, srcOut: 15)], p)
        // Sound unchanged: same source ranges, end to end.
        XCTAssertEqual(clips.reduce(0) { $0 + $1.duration }, 12, accuracy: 1e-9)
        // 1–5 on a, the 0.5 s flash of b at 5 joins it, the switch at 9.85 (0.15 s before the cut) moves onto the cut.
        XCTAssertEqual(clips.filter { $0.srcOut <= 10 }.map(\.videoAsset), ["a"])
        // Second piece is all b, picture from b's own time (2 s offset).
        let last = clips.last!
        XCTAssertEqual(last.videoAsset, "b")
        XCTAssertEqual(last.videoStart, 10, accuracy: 1e-9)
    }

    func testEditorsAngleWinsAndCanBeHandedBack() {
        let words = (0..<20).map { Word(text: "w\($0)", start: Double($0) * 0.5 + 0.1, end: Double($0) * 0.5 + 0.4) }
        var a = analysis("a", [Float](repeating: -30, count: 1200), words: words)
        a.speech = [TimeSpan(0, 12)]
        let an = ["a": a, "b": analysis("b", [Float](repeating: -30, count: 1200))]
        var p = Project(name: "t", media: [asset("a", 12), asset("b", 12)], clips: [], removed: [], pacing: .tight)
        var g = MulticamGroup(id: "g", audio: "a", angles: [Angle(assetId: "a", offset: 0, score: 1), Angle(assetId: "b", offset: 0, score: 1)])
        g.auto = [AngleCut(at: 0, angle: "a")]
        p.multicam = [g]
        ProjectEditor.replan(&p, an)
        XCTAssertTrue(p.clips.allSatisfy { $0.videoAsset == "a" })
        let before = p.duration
        ProjectEditor.setAngle(&p, an, asset: "a", TimeSpan(3, 6), angle: "b")
        XCTAssertEqual(p.duration, before, accuracy: 1e-9, "changing angle never changes the sound")
        XCTAssertTrue(p.clips.contains { $0.videoAsset == "b" && $0.srcIn <= 3.01 && $0.srcOut >= 5.99 })
        ProjectEditor.setAngle(&p, an, asset: "a", TimeSpan(3, 6), angle: nil)
        XCTAssertTrue(p.clips.allSatisfy { $0.videoAsset == "a" })
    }

    func testFaceActivityIgnoresOneBigJump() {
        // Talking: mouth opens and closes a little every frame. Drinking: one big jump and back.
        let talk = FaceActivity.Track(fps: 10, frames: (0..<20).map { i in [FaceActivity.Face(x: 0.3, y: 0.5, h: 0.2, open: i % 2 == 0 ? 0.05 : 0.09, conf: 0.9)] })
        let drink = FaceActivity.Track(fps: 10, frames: (0..<20).map { i in [FaceActivity.Face(x: 0.3, y: 0.5, h: 0.2, open: i == 10 ? 0.5 : 0.02, conf: 0.9)] })
        XCTAssertGreaterThan(talk.activity(TimeSpan(0, 2)), drink.activity(TimeSpan(0, 2)))
    }

    func testOlderProjectsStillOpen() throws {
        var p = Project(name: "t", media: [asset("a", 10)], clips: [Clip(assetId: "a", srcIn: 0, srcOut: 5)], removed: [], pacing: .tight)
        p.multicam = []
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
        json.removeValue(forKey: "multicam")
        let back = try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(back.multicam.isEmpty)
        XCTAssertEqual(back.clips.first?.videoAsset, "a")
    }
}

extension MulticamTests {
    func testChangingSoundCameraKeepsTheEdits() {
        let words = (0..<20).map { Word(text: "w\($0)", start: Double($0) * 0.5 + 0.1, end: Double($0) * 0.5 + 0.4) }
        var a = analysis("a", [Float](repeating: -30, count: 1500), words: words); a.speech = [TimeSpan(0, 12)]
        // Camera b started 2 s later: the same words 2 s earlier in its own time.
        var b = analysis("b", [Float](repeating: -30, count: 1500), words: words.map { Word(text: $0.text, start: $0.start - 2 + 2.5, end: $0.end - 2 + 2.5) })
        b.speech = [TimeSpan(0, 12)]
        b.words = words.map { Word(text: $0.text, start: $0.start - 2, end: $0.end - 2) }.filter { $0.start >= 0 }
        let an = ["a": a, "b": b]
        var p = Project(name: "t", media: [asset("a", 15), asset("b", 15)], clips: [], removed: [], pacing: .tight)
        p.multicam = [MulticamGroup(id: "g", audio: "a", angles: [Angle(assetId: "a", offset: 0, score: 1), Angle(assetId: "b", offset: 2, score: 0.9)])]
        ProjectEditor.replan(&p, an)
        ProjectEditor.removeSource(&p, an, asset: "a", TimeSpan(6, 7), note: "test")
        ProjectEditor.setSoundAngle(&p, an, group: "g", to: "b", findings: [])
        XCTAssertEqual(p.multicam[0].audio, "b")
        XCTAssertEqual(p.manualRemovals.first?.assetId, "b")
        XCTAssertEqual(p.manualRemovals.first?.span.start ?? 0, 4, accuracy: 1e-9, "the cut moved to b's own time")
        XCTAssertEqual(p.multicam[0].angle("a")?.offset ?? 0, -2, accuracy: 1e-9)
        XCTAssertTrue(p.clips.allSatisfy { $0.assetId == "b" })
        XCTAssertFalse(p.clips.contains { $0.srcIn < 4.5 && $0.srcOut > 4.5 }, "the cut part stays cut")
    }
}

/// A separate sound recorder: its file has no picture, carries the sound, and the cameras give the picture.
final class SoundRecorderTests: XCTestCase {
    let mt = MulticamTests()

    func testRecorderCarriesTheSoundAndCamerasThePicture() {
        let room = mt.conversation(seconds: 220, seed: 11)
        var rec = mt.asset("r", 200); rec.width = 0; rec.height = 0; rec.fpsNum = 30   // a .wav
        let a = mt.asset("a", 150), b = mt.asset("b", 150)
        let unsynced = { () -> MediaAsset in var s = mt.asset("s", 100); s.width = 0; s.height = 0; return s }()
        let an = ["r": mt.analysis("r", Array(room.prefix(20000))),
                  "a": mt.analysis("a", Array(room.dropFirst(500).prefix(15000))),
                  "b": mt.analysis("b", Array(room.dropFirst(800).prefix(15000))),
                  "s": mt.analysis("s", mt.conversation(seconds: 100, seed: 99))]
        let groups = Multicam.findGroups([a, b, rec, unsynced], an)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].audio, "r", "the recorder carries the sound")
        XCTAssertEqual(groups[0].angle("a")!.offset, 5, accuracy: 0.02)
        var p = Project(name: "t", media: [a, b, rec, unsynced], clips: [], removed: [], pacing: .tight)
        p.multicam = groups
        XCTAssertEqual(p.storyOrder.map(\.id), ["r"], "cameras are angles; an unsynced sound file is never a picture clip")
        // With no automatic cut yet, the picture still comes from a camera that was rolling, never the recorder.
        let pieces = Multicam.apply([Clip(id: "c", assetId: "r", srcIn: 10, srcOut: 40)], p)
        XCTAssertFalse(pieces.isEmpty)
        for c in pieces { XCTAssertNotNil(c.video, "a piece shows the recorder's (missing) picture"); XCTAssertNotEqual(c.videoAsset, "r") }
        // Before any camera rolled (source 0–4 s) there's nothing to show but the recorder.
        XCTAssertNil(MediaCheck.why(rec, against: a), "a sound file isn't left out for its shape or rate")
    }
}
