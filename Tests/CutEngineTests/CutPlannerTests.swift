import XCTest
@testable import CutEngine

/// Synthetic take: speech at known times, room tone between. Checks the rules the editor relies on.
final class CutPlannerTests: XCTestCase {
    let asset = MediaAsset(id: "a", path: "/tmp/a.mov", duration: 20, fpsNum: 60000, fpsDen: 1001,
                           width: 3840, height: 2160, hasAudio: true, startTimecodeFrames: nil, startTimecode: nil)

    /// Phrases (start, end) → envelope, speech spans and one word per phrase.
    func analysis(_ phrases: [(Double, Double)], words: [String]? = nil) -> MediaAnalysis {
        let hop = 0.01
        var env = [Float](repeating: -74, count: 2000)
        for (s, e) in phrases { for i in Int(s / hop)..<Int(e / hop) { env[i] = -25 } }
        let speech = phrases.map { TimeSpan($0.0, $0.1) }
        let w = phrases.enumerated().map { i, p in Word(text: words?[i] ?? "w\(i)", start: p.0, end: p.1) }
        return MediaAnalysis(assetId: "a", envelope: env, hop: hop, noiseFloorDb: -74, speechLevelDb: -25,
                             thresholdDb: -55, speech: speech, words: w)
    }

    func testLongPausesAreShortenedAndShortOnesKept() {
        // 0.3 s pause (kept at Tight), 1.5 s pause (cut down).
        let a = analysis([(1, 3), (3.3, 5), (6.5, 8)])
        let plan = CutPlanner.plan(asset: asset, analysis: a, findings: [], pacing: .tight)
        XCTAssertEqual(plan.clips.count, 2)
        let report = EditCheck.check(clips: plan.clips, analysis: a, duration: asset.duration)
        XCTAssertEqual(report.loudCutPoints.count, 0)
        XCTAssertEqual(report.clippedWords.count, 0)
        // Kept pause after the cut is tail + lead, within a frame either way.
        let gapKept = (plan.clips[0].srcOut - 5) + (6.5 - plan.clips[1].srcIn)
        XCTAssertEqual(gapKept, Pacing.tight.tail + Pacing.tight.lead, accuracy: 2 * asset.frameDuration)
    }

    func testEveryEditIsOnAFrame() {
        let a = analysis([(1.003, 2.017), (4.011, 6.29)])
        let plan = CutPlanner.plan(asset: asset, analysis: a, findings: [], pacing: .punchy)
        for c in plan.clips {
            for t in [c.srcIn, c.srcOut] where t < asset.duration {
                let frames = t / asset.frameDuration
                XCTAssertEqual(frames, frames.rounded(), accuracy: 1e-6)
            }
        }
    }

    func testFlubIsRemovedWithItsPause() {
        let a = analysis([(1, 2), (2.6, 3.5), (4, 6)], words: ["take", "one", "take"])
        let f = FlubDetector.Finding(from: 1, to: 1, reason: .falseStart, note: "test")
        let plan = CutPlanner.plan(asset: asset, analysis: a, findings: [f], pacing: .natural)
        let kept = plan.clips.map { TimeSpan($0.srcIn, $0.srcOut) }
        XCTAssertFalse(kept.contains { $0.contains(3.0) }, "the false start must be gone")
        XCTAssertTrue(plan.removed.contains { $0.reason == .falseStart })
    }

    func testEditorDecisionsSurvivePacingChanges() {
        let a = analysis([(1, 3), (4, 6), (8, 10)])
        let manual = [RemovedRange(id: "m", assetId: "a", span: TimeSpan(4, 6), reason: .manual, note: "")]
        for pacing in Pacing.allCases {
            let plan = CutPlanner.plan(asset: asset, analysis: a, findings: [], pacing: pacing.feel, manual: manual, splitPoints: [9])
            XCTAssertFalse(plan.clips.contains { $0.srcIn < 5 && $0.srcOut > 5 }, "manual removal lost at \(pacing)")
            XCTAssertTrue(plan.clips.contains { abs($0.srcOut - 9) < asset.frameDuration }, "split lost at \(pacing)")
        }
    }

    func testRepeatedLineIsCaughtWithoutAI() {
        let text = "YouTube now gets twice as much as Netflix . YouTube now gets twice as much as Netflix and nobody"
        let words = text.split(separator: " ").enumerated().map { Word(text: String($1), start: Double($0) * 0.4, end: Double($0) * 0.4 + 0.3) }
        let found = FlubDetector.repeatedTakes(words)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.from, 0)
        XCTAssertEqual(found.first?.to, 8)  // words 0–8: the first delivery plus its "." token
    }

    func testScriptedRepeatPhraseIsNotARetake() {
        // "let me say that again" is content, not a retake, when nothing is actually repeated.
        let text = "nobody is making TV for it let me say that again because it is wild"
        let words = text.split(separator: " ").enumerated().map { Word(text: String($1), start: Double($0) * 0.4, end: Double($0) * 0.4 + 0.3) }
        XCTAssertTrue(FlubDetector.repeatedTakes(words).isEmpty)
    }

    func testWordInSilenceMovesToTheNextSound() {
        let speech = [TimeSpan(1, 2), TimeSpan(3.5, 4.2)]
        let aligned = Transcriber.align([Word(text: "on", start: 2.6, end: 2.8)], to: speech)
        XCTAssertEqual(aligned[0].start, 3.5, accuracy: 0.001)
    }
}
