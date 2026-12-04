import XCTest
@testable import CutEngine

/// Many clips, one story: matching the same line across takes, choosing one, and assembling in order.
final class TakeMatcherTests: XCTestCase {
    func asset(_ id: String, tc: Int) -> MediaAsset {
        MediaAsset(id: id, path: "/tmp/\(id).mov", duration: 30, fpsNum: 25, fpsDen: 1, width: 3840, height: 2160,
                   hasAudio: true, startTimecodeFrames: tc, startTimecode: nil)
    }

    /// Lines of words, each line a phrase of sound; one word per 0.3 s, 1 s pause between lines.
    func analysis(_ id: String, _ lines: [String]) -> MediaAnalysis {
        let hop = 0.01
        var env = [Float](repeating: -74, count: 3000)
        var words: [Word] = [], speech: [TimeSpan] = []
        var t = 1.0
        for line in lines {
            let ws = line.split(separator: " ").map(String.init)
            let s = t
            for (k, w) in ws.enumerated() { words.append(Word(text: k == ws.count - 1 ? w + "." : w, start: t, end: t + 0.28)); t += 0.3 }
            speech.append(TimeSpan(s, t))
            for i in Int(s / hop)..<Int(t / hop) { env[i] = -25 }
            t += 1.0
        }
        return MediaAnalysis(assetId: id, envelope: env, hop: hop, noiseFloorDb: -74, speechLevelDb: -25,
                             thresholdDb: -55, speech: speech, words: words)
    }

    func project(_ media: [MediaAsset]) -> Project {
        var p = Project(name: "t", media: media, clips: [], removed: [], pacing: .tight)
        p.order = ProjectEditor.defaultOrder(media)
        return p
    }

    /// Words of the edit, in playing order.
    func playedText(_ p: Project, _ an: [String: MediaAnalysis]) -> [String] {
        p.clips.flatMap { c in an[c.assetId]!.words.filter { ($0.start + $0.end) / 2 >= c.srcIn && ($0.start + $0.end) / 2 < c.srcOut }.map(\.text) }
    }

    func testSameLineAcrossClipsIsOneLineInTheEdit() {
        let a = analysis("A", ["welcome to the show tonight", "we have a great guest here"])
        let b = analysis("B", ["we have a really great guest here", "she flew in from paris today"])
        var p = project([asset("B", tc: 2000), asset("A", tc: 1000)])
        let an = ["A": a, "B": b]
        ProjectEditor.matchTakes(&p, an)
        XCTAssertEqual(p.takeGroups.count, 1)
        XCTAssertEqual(p.takeGroups[0].takes.count, 2)
        // The fuller delivery (clip B) wins; the line plays once, in story order.
        XCTAssertEqual(p.takeGroups[0].takes[p.takeGroups[0].chosen].assetId, "B")
        let words = playedText(p, an).joined(separator: " ")
        XCTAssertEqual(words, "welcome to the show tonight. we have a really great guest here. she flew in from paris today.")
    }

    func testMixingTakesKeepsStoryOrder() {
        // Two full takes of a three-line scene; force line 1 from take B and lines 2–3 from take A.
        let a = analysis("A", ["first line of the scene here", "second line of the scene here", "third line of the scene here"])
        let b = analysis("B", ["first line of the scene here", "second line of the scene here", "third line of the scene here"])
        var p = project([asset("A", tc: 1000), asset("B", tc: 2000)])
        let an = ["A": a, "B": b]
        ProjectEditor.matchTakes(&p, an)
        XCTAssertEqual(p.takeGroups.count, 3)
        let g1 = p.takeGroups.first { $0.text.hasPrefix("first") }!
        ProjectEditor.useTake(&p, an, group: g1.id, take: g1.takes.firstIndex { $0.assetId == "B" }!)
        for g in p.takeGroups where !g.text.hasPrefix("first") {
            ProjectEditor.useTake(&p, an, group: g.id, take: g.takes.firstIndex { $0.assetId == "A" }!)
        }
        let played = playedText(p, an).filter { ["first", "second", "third"].contains($0) }
        XCTAssertEqual(played, ["first", "second", "third"], "the scene must play in order whatever takes are used")
        XCTAssertEqual(p.clips.first?.assetId, "B")
    }

    func testStaysInOneTakeWhenTakesAreEqual() {
        let lines = ["first line of the scene here", "second line of the scene here", "third line of the scene here"]
        var p = project([asset("A", tc: 1000), asset("B", tc: 2000)])
        let an = ["A": analysis("A", lines), "B": analysis("B", lines)]
        ProjectEditor.matchTakes(&p, an)
        let used = Set(p.takeGroups.map { $0.takes[$0.chosen].assetId })
        XCTAssertEqual(used.count, 1, "equal takes: no jumping between takes line by line")
    }

    func testUnrelatedClipsAreNotMatchedAndNothingOverlaps() {
        let a = analysis("A", ["this is where the stadium is", "and over there is the park"])
        let b = analysis("B", ["he used to play for everton", "then he went to liverpool after"])
        var p = project([asset("A", tc: 1000), asset("B", tc: 2000)])
        let an = ["A": a, "B": b]
        ProjectEditor.matchTakes(&p, an)
        XCTAssertTrue(p.takeGroups.isEmpty)
        for id in ["A", "B"] {
            let mine = p.clips.filter { $0.assetId == id }
            for (x, y) in zip(mine, mine.dropFirst()) { XCTAssertLessThanOrEqual(x.srcOut, y.srcIn + 1e-9, "pieces overlap in \(id)") }
        }
        XCTAssertEqual(playedText(p, an).count, a.words.count + b.words.count)
    }

    func testYourPickSurvivesRematching() {
        let a = analysis("A", ["we have a great guest here"]), b = analysis("B", ["we have a really great guest here"])
        var p = project([asset("A", tc: 1000), asset("B", tc: 2000)])
        let an = ["A": a, "B": b]
        ProjectEditor.matchTakes(&p, an)
        let g = p.takeGroups[0]
        let other = g.takes.firstIndex { $0.assetId == "A" }!
        ProjectEditor.useTake(&p, an, group: g.id, take: other)
        ProjectEditor.matchTakes(&p, an)
        XCTAssertEqual(p.takeGroups[0].takes[p.takeGroups[0].chosen].assetId, "A")
    }

    func testOrderComesFromTimecodeAndOddClipsAreLeftOut() {
        var vertical = asset("V", tc: 1500); vertical.width = 2160; vertical.height = 3840
        let media = [asset("B", tc: 2000), asset("A", tc: 1000), vertical]
        XCTAssertEqual(ProjectEditor.defaultOrder(media), ["A", "V", "B"])
        XCTAssertEqual(MediaCheck.mismatched(media, order: ProjectEditor.defaultOrder(media)).map(\.id), ["V"])
    }

    func testStageOneProjectFileStillOpens() throws {
        let json = #"{"name":"old","media":[{"id":"a","path":"/tmp/a.mov","duration":20,"fpsNum":25,"fpsDen":1,"width":1920,"height":1080,"hasAudio":true}],"clips":[],"removed":[],"pacing":"tight","notes":[],"createdAt":"2026-12-04T16:00:00Z","updatedAt":"2026-12-04T16:00:00Z","manualRemovals":[],"restoredSpans":[{"start":1,"end":2}],"splitPoints":[3.5],"findings":{}}"#
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let p = try dec.decode(Project.self, from: Data(json.utf8))
        XCTAssertEqual(p.restored["a"], [TimeSpan(1, 2)])
        XCTAssertEqual(p.splits["a"], [3.5])
        XCTAssertEqual(p.storyOrder.map(\.id), ["a"])
    }
}
