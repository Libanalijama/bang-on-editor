import XCTest
@testable import CutEngine

/// Stage 5: B-roll pinned to the story, dissolves and J/L cuts, markers.
final class TimelineTests: XCTestCase {
    func asset(_ id: String, _ d: Double) -> MediaAsset {
        MediaAsset(id: id, path: "/tmp/\(id).mov", duration: d, fpsNum: 25, fpsDen: 1, width: 1280, height: 720,
                   hasAudio: true, startTimecodeFrames: nil, startTimecode: nil)
    }
    /// Two shots of one file: 10–20 s and 30–40 s, plus a B-roll file.
    func project() -> Project {
        var p = Project(name: "t", media: [asset("a", 60), asset("b", 8)], clips: [
            Clip(id: "c1", assetId: "a", srcIn: 10, srcOut: 20), Clip(id: "c2", assetId: "a", srcIn: 30, srcOut: 40)],
            removed: [], pacing: .tight)
        p.broll = ["b"]
        return p
    }

    func testBrollStaysPinnedToItsMomentWhenEarlierFootageIsCut() {
        var p = project()
        let id = ProjectEditor.addOverlay(&p, asset: "b", srcIn: 0, length: 3, anchorAsset: "a", anchorSource: 32)!
        XCTAssertEqual(p.placedOverlays.first?.start ?? -1, 12, accuracy: 1e-9)
        p.clips[0].srcIn = 14                                         // four seconds cut earlier in the story
        XCTAssertEqual(p.placedOverlays.first?.start ?? -1, 8, accuracy: 1e-9)
        XCTAssertEqual(p.placedOverlays.first?.overlay.id, id)
        p.clips.remove(at: 1)                                         // its moment is gone: it leaves the timeline
        XCTAssertTrue(p.placedOverlays.isEmpty)
    }

    func testCutStyleFollowsTheIncomingShotAndIsClamped() {
        var p = project()
        ProjectEditor.setCutStyle(&p, at: 1, dissolve: 9, audioLead: 0.5)
        XCTAssertEqual(p.style(at: 1)?.dissolve, 3, "clamped to 3 s")
        let pc = CompositionBuilder.pieces(p)
        XCTAssertEqual(pc[1].dissolveIn, 3, accuracy: 1e-9)
        var short = p; short.clips[1].srcOut = 32                     // a 2 s shot: dissolve capped at 80% of it
        XCTAssertEqual(CompositionBuilder.pieces(short)[1].dissolveIn, 1.6, accuracy: 1e-9)
        XCTAssertEqual(pc[0].dissolveOut, pc[1].dissolveIn)
        XCTAssertEqual(pc[1].leadIn, 0.5, accuracy: 1e-9)
        XCTAssertEqual(pc[1].audioFrom, 9.5, accuracy: 1e-9)
        XCTAssertEqual(pc.last!.start + pc.last!.clip.duration, 20.0, accuracy: 1e-9, "styles never change the length")
        // Clearing both removes the style.
        ProjectEditor.setCutStyle(&p, at: 1, dissolve: 0, audioLead: 0)
        XCTAssertNil(p.style(at: 1))
    }

    func testLCutLimitedByFootageAfterTheOutgoingShot() {
        var p = project()
        p.clips[0].srcOut = 59.8                                      // only 0.2 s of file left after shot 1
        ProjectEditor.setCutStyle(&p, at: 1, audioLead: -1)
        XCTAssertEqual(CompositionBuilder.pieces(p)[1].leadIn, -0.2, accuracy: 1e-9, "only 0.2 s of sound to run on")
    }

    func testMarkerFollowsTheEdit() {
        var p = project()
        ProjectEditor.addMarker(&p, asset: "a", source: 35, note: "laugh")
        let m = p.markers[0]
        XCTAssertEqual(p.timelineTime(asset: m.assetId, source: m.source) ?? -1, 15, accuracy: 1e-9)
    }
}

/// Stage 6: graphics designed from scratch — model, placement, briefs, Ask operations.
final class GraphicsTests: XCTestCase {
    func testGraphicFollowsTheEditAndSurvivesSaving() {
        var p = TimelineTests().project()
        p.graphics.append(Graphic(label: "pop", brief: "a pop-up", anchorAsset: "a", anchorSource: 32, duration: 3))
        XCTAssertEqual(p.placedGraphics.first?.start ?? -1, 12, accuracy: 1e-9)
        p.clips[0].srcIn = 15
        XCTAssertEqual(p.placedGraphics.first?.start ?? -1, 7, accuracy: 1e-9, "moves with a cut earlier in the story")
        p.brand.style = "MrBeast"
        let back = try! JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back.graphics, p.graphics)
        XCTAssertEqual(back.brand, p.brand)
    }

    func testOldTemplateGraphicsDontBreakAProject() throws {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(TimelineTests().project())) as! [String: Any]
        json["graphics"] = [["id": "x", "kind": "stat", "text": "73%"]]
        json["brand"] = ["font": "Avenir Next", "panelOpacity": 0.7]
        let p = try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(p.graphics.isEmpty)
        XCTAssertEqual(p.clips.count, 2)
    }

    func testBriefCarriesSpeechTimingAndChanges() {
        var g = Graphic(label: "pop", brief: "Big yellow 100 PERCENT", anchorAsset: "a", anchorSource: 32, duration: 3)
        g.revisions = ["make it red"]; g.pending = "slower in"
        let b = GraphicStudio.brief(g, project: TimelineTests().project(), size: CGSize(width: 1920, height: 1080), duration: 3,
                                    speech: " 0.00  one hundred percent")
        XCTAssertTrue(b.contains("1920×1080") && b.contains("3.00 s"))
        XCTAssertTrue(b.contains("1. make it red") && b.contains("slower in") && b.contains("one hundred percent"))
    }

    func testReviewScriptSamplesTheWholeGraphic() {
        let s = GraphicStudio.reviewScript(size: CGSize(width: 1920, height: 1080), duration: 6)
        XCTAssertTrue(s.contains("0.50 1.50 2.50 3.50 4.50 5.50"))
        XCTAssertTrue(s.contains("tile=3x2") && s.contains("--format mov"))
    }
}
