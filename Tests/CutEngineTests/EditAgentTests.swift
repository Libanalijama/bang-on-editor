import XCTest
@testable import CutEngine

/// The parts of plain-English editing that don't depend on the AI's judgement: reading its answer,
/// refusing what doesn't exist, grouping changes, and putting cuts in the pauses.
final class EditAgentTests: XCTestCase {
    let asset = MediaAsset(id: "a", path: "/tmp/a.mov", duration: 20, fpsNum: 60000, fpsDen: 1001,
                           width: 3840, height: 2160, hasAudio: true, startTimecodeFrames: nil, startTimecode: nil)

    /// Five phrases with pauses; Whisper-style word times that run late into the next phrase.
    func fixture() -> (Project, MediaAnalysis) {
        let hop = 0.01
        let phrases: [(Double, Double)] = [(1, 2.5), (3, 4.5), (5, 6.5), (7, 8.5), (9, 10.5)]
        var env = [Float](repeating: -74, count: 2000)
        for (s, e) in phrases { for i in Int(s / hop)..<Int(e / hop) { env[i] = -25 } }
        // Word edges lag 0.2 s, as Whisper's do after a pause.
        let words = phrases.enumerated().map { i, p in Word(text: "phrase\(i)", start: p.0 + 0.2, end: p.1 + 0.2) }
        let a = MediaAnalysis(assetId: "a", envelope: env, hop: hop, noiseFloorDb: -74, speechLevelDb: -25,
                              thresholdDb: -55, speech: phrases.map { TimeSpan($0.0, $0.1) }, words: words)
        var p = Project(name: "t", media: [asset], clips: [], removed: [], pacing: .tight)
        ProjectEditor.replan(&p, [a.assetId: a])
        return (p, a)
    }

    func testReadsAnswerWrappedInChatter() {
        let raw = "Sure! Here you go:\n```json\n{\"mode\":\"apply\",\"reply\":\"Cut it.\",\"operations\":[{\"op\":\"remove_words\",\"from\":1,\"to\":2}]}\n```"
        let a = EditAgent.parse(raw, provider: "claude")
        XCTAssertEqual(a?.mode, "apply")
        XCTAssertEqual(a?.operations.first?.from, 1)
        XCTAssertNil(EditAgent.parse("no json here", provider: "claude"))
        XCTAssertEqual(EditAgent.parse("{\"mode\":\"weird\",\"reply\":\"x\"}", provider: "c")?.mode, "apply")
    }

    func testRejectsWordsThatDontExist() {
        let (p, a) = fixture()
        let out = EditAgent.apply([.init(op: "remove_words", from: 3, to: 99), .init(op: "restore_cut", id: "c42"),
                                   .init(op: "fly_to_moon")], to: p, analyses: [a.assetId: a])
        XCTAssertTrue(out.applied.isEmpty)
        XCTAssertEqual(out.rejected.count, 3)
        XCTAssertEqual(out.project.duration, p.duration, accuracy: 1e-9, "nothing may change")
    }

    func testSeveralChangesAreOneResult() {
        let (p, a) = fixture()
        let out = EditAgent.apply([.init(op: "remove_words", from: 1, to: 1), .init(op: "remove_words", from: 3, to: 3),
                                   .init(op: "set_pacing", pacing: "punchy")], to: p, analyses: [a.assetId: a])
        XCTAssertEqual(out.applied.count, 3)
        XCTAssertFalse(ProjectEditor.isKept(a.words[1], asset: "a", in: out.project.clips))
        XCTAssertFalse(ProjectEditor.isKept(a.words[3], asset: "a", in: out.project.clips))
        XCTAssertTrue(ProjectEditor.isKept(a.words[2], asset: "a", in: out.project.clips))
        XCTAssertEqual(out.project.pacing, .punchy)
    }

    func testCutsLandInThePausesNotOnSound() {
        let (p, a) = fixture()
        for r in [1...1, 1...3, 0...0, 4...4, 2...3] {
            let out = EditAgent.apply([.init(op: "remove_words", from: r.lowerBound, to: r.upperBound)], to: p, analyses: [a.assetId: a])
            let check = EditCheck.check(clips: out.project.clips, analysis: a, duration: asset.duration)
            XCTAssertEqual(check.loudCutPoints.count, 0, "cut on sound removing \(r)")
            // Every phrase outside the range is still whole.
            for i in a.speech.indices where !r.contains(i) {
                let s = a.speech[i]
                XCTAssertTrue(out.project.clips.contains { $0.srcIn <= s.start + 1e-6 && $0.srcOut >= s.end - 1e-6 }, "phrase \(i) clipped removing \(r)")
            }
        }
    }

    func testBringItBackRestoresExactly() {
        let (p, a) = fixture()
        let cut = EditAgent.apply([.init(op: "remove_words", from: 2, to: 2)], to: p, analyses: [a.assetId: a]).project
        let back = EditAgent.apply([.init(op: "restore_words", from: 2, to: 2)], to: cut, analyses: [a.assetId: a]).project
        XCTAssertEqual(back.duration, p.duration, accuracy: 0.05)
        XCTAssertTrue(ProjectEditor.isKept(a.words[2], asset: "a", in: back.clips))
    }

    func testDrasticChangeIsHeld() {
        let (p, a) = fixture()
        let out = EditAgent.apply([.init(op: "remove_words", from: 0, to: 3)], to: p, analyses: [a.assetId: a])
        XCTAssertTrue(EditAgent.isDrastic(before: p, after: out.project))
        let small = EditAgent.apply([.init(op: "remove_words", from: 2, to: 2)], to: p, analyses: [a.assetId: a])
        XCTAssertFalse(EditAgent.isDrastic(before: p, after: small.project))
    }
}

final class ChatLogTests: XCTestCase {
    func testOlderChatLogStillOpens() throws {
        let old = #"[{"id":"1","role":"user","text":"cut it","at":"2026-12-04T17:00:00Z","applied":[],"suggested":[],"options":[],"failed":false}]"#
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let turns = try dec.decode([EditAgent.Turn].self, from: Data(old.utf8))
        XCTAssertEqual(turns.first?.text, "cut it")
        XCTAssertEqual(turns.first?.suggestedPreview, [])
    }
}
