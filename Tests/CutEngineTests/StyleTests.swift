import CoreGraphics
import XCTest
@testable import CutEngine

/// Stage 8: measuring a reference, matching pauses, punch-in zooms.
final class StyleTests: XCTestCase {
    func testShotLengthsAndPercentiles() {
        let s = StyleAnalyzer.shots(cuts: [2, 4, 7, 7.02], length: 10)
        XCTAssertEqual(s, [2, 2, 3, 3], "a double detection is one cut, and the ends count")
        XCTAssertEqual(StyleAnalyzer.percentile([1, 2, 3, 4], 0.5)!, 2.5, accuracy: 1e-9)
    }

    func testPausesUntrustedWhenSpeechCoversEverything() {
        let talky = (0..<20).map { TimeSpan(Double($0), Double($0) + 0.99) }        // music under the voice: no gaps
        XCTAssertNil(StyleAnalyzer.pauses(speech: talky, length: 20))
        let real = (0..<20).map { TimeSpan(Double($0) * 1.5, Double($0) * 1.5 + 1.2) }
        let p = StyleAnalyzer.pauses(speech: real, length: 30)
        XCTAssertEqual(p?.median ?? 0, 0.3, accuracy: 1e-6)
    }

    func testReferenceFeelIsClamped() {
        var r = ReferenceStyle(path: "/x.mp4", analysedSeconds: 60, cutsPerMinute: 10, medianShot: 3, shortShot: 2, longShot: 5)
        XCTAssertNil(r.feel)
        r.medianPause = 0.2; r.longPause = 3
        XCTAssertEqual(r.feel?.maxPause, 0.9)
        r.longPause = 0.05
        XCTAssertEqual(r.feel?.maxPause, 0.12)
    }

    func testPunchInsAlternateLandBetweenWordsAndFollowTheEdit() {
        let (p0, a) = EditAgentTests().fixture()
        var p = p0
        p.punches = Punches.plan(p, [a.assetId: a], every: 1.5, zoom: 1.2, motion: .cut)
        XCTAssertGreaterThanOrEqual(p.punches.count, 3)
        XCTAssertEqual(p.punches.map(\.zoom).prefix(3), [1.2, 1, 1.2], "in, out, in")
        let starts = Set(a.words.map(\.start) + p.clips.map(\.srcIn))
        for z in p.punches { XCTAssertTrue(starts.contains { abs($0 - z.source) < 1e-9 }, "on a word start or a cut, never mid-word") }
        let placed = p.placedPunches
        for (x, y) in zip(placed, placed.dropFirst()) { XCTAssertGreaterThan(y.start - x.start, 1.5 * 0.69) }
        let back = try! JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back.punches, p.punches)
    }

    func testSmoothZoomEasesAndStaysCovered() {
        let (p0, a) = EditAgentTests().fixture()
        var p = p0
        let w = a.words[1]
        p.punches = [Punch(assetId: "a", source: w.start, zoom: 1.3, ramp: 0.4)]
        let t = p.placedPunches[0].start
        XCTAssertEqual(p.zoom(at: t - 0.1).0, 1)
        XCTAssertEqual(p.zoom(at: t + 0.2).0, 1.15, accuracy: 1e-6, "halfway through the ease")
        XCTAssertLessThan(p.zoom(at: t + 0.05).0, 1.0 + 0.3 * 0.125 + 1e-6, "slow start")
        XCTAssertEqual(p.zoom(at: t + 1).0, 1.3)
        // Zooming about any point inside the frame keeps the frame covered.
        let size = CGSize(width: 1920, height: 1080)
        let r = CGRect(origin: .zero, size: size).applying(Punches.transform((1.3, 0.9, 0.1), renderSize: size))
        XCTAssertTrue(r.contains(CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)))
    }

    func testAskPunchInsAndRemoval() {
        let (p, a) = EditAgentTests().fixture()
        var op = EditAgent.Operation(op: "punch_ins", seconds: 1.5); op.zoom = 1.25
        let out = EditAgent.apply([op], to: p, analyses: [a.assetId: a])
        XCTAssertFalse(out.project.punches.isEmpty, "\(out.rejected)")
        XCTAssertTrue(out.project.punches.contains { $0.ramp > 0 } || out.project.punches.allSatisfy { $0.zoom == 1 || $0.ramp == 0 })
        var off = EditAgent.Operation(op: "punch_ins"); off.zoom = 1
        XCTAssertTrue(EditAgent.apply([off], to: out.project, analyses: [a.assetId: a]).project.punches.isEmpty)
        XCTAssertFalse(EditAgent.apply([.init(op: "match_reference")], to: p, analyses: [a.assetId: a]).rejected.isEmpty,
                       "no reference to match")
    }

    func testMatchingAReferenceSetsFeelPunchesAndHouseStyle() {
        let (p0, a) = EditAgentTests().fixture()
        var p = p0
        var r = ReferenceStyle(path: "/ref.mp4", analysedSeconds: 60, cutsPerMinute: 30, medianShot: 1.5, shortShot: 1, longShot: 2)
        r.medianPause = 0.15; r.longPause = 0.25; r.summary = "Loud, fast, yellow captions"; r.punchIns = true; r.punchZoom = 1.2
        let notes = StyleMatch.apply(r, to: &p, [a.assetId: a])
        XCTAssertEqual(p.feel.maxPause, 0.25, accuracy: 1e-9)
        XCTAssertFalse(p.punches.isEmpty)
        XCTAssertTrue(p.brand.style.contains("yellow captions"))
        XCTAssertEqual(p.reference?.summary, r.summary)
        XCTAssertGreaterThanOrEqual(notes.count, 3)
        ProjectEditor.setPacing(&p, [a.assetId: a], .natural)
        XCTAssertNil(p.feelOverride, "choosing a pacing again replaces the matched pauses")
    }
}
