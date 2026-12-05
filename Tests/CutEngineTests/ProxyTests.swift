import AVFoundation
import XCTest
@testable import CutEngine

final class ProxyTests: XCTestCase {
    /// Real-footage check (set BOE_PROXY_PROJECT): random frame grabs (= scrubbing) from originals vs proxies.
    func testProxiesScrubFaster() async throws {
        let path = ProcessInfo.processInfo.environment["BOE_PROXY_PROJECT"] ?? ""
        try XCTSkipUnless(FileManager.default.fileExists(atPath: path))
        let p = try ProjectFiles.load(path)
        XCTAssertFalse(p.proxies.isEmpty)
        var times: [Bool: Double] = [:]
        for useProxies in [false, true] {
            let b = try await CompositionBuilder.build(p, proxies: useProxies)
            XCTAssertEqual(b.renderSize.width, 4096, "the frame stays the original's size")
            let gen = AVAssetImageGenerator(asset: b.composition)
            gen.videoComposition = b.videoComposition
            gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
            gen.maximumSize = CGSize(width: 1280, height: 720)
            var rng = SystemRandomNumberGenerator()
            let t0 = Date()
            for _ in 0..<24 {
                let t = Double.random(in: 0..<(p.duration - 1), using: &rng)
                _ = try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600))
            }
            times[useProxies] = Date().timeIntervalSince(t0) / 24
        }
        print(String(format: "SCRUB originals %.0f ms/frame, proxies %.0f ms/frame", times[false]! * 1000, times[true]! * 1000))
        XCTAssertLessThan(times[true]!, times[false]!)
    }

    func testVersionsAndAtomicSave() throws {
        let dir = NSTemporaryDirectory() + "boe-v-\(UUID().uuidString)"
        let path = dir + "/p.json"
        var p = TimelineTests().project()
        try ProjectFiles.save(p, to: path)
        XCTAssertNotNil(ProjectFiles.snapshot(p, path: path))
        XCTAssertNil(ProjectFiles.snapshot(p, path: path), "at most one every two minutes")
        p.name = "changed"
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertNotNil(ProjectFiles.snapshot(p, path: path, force: true))
        let v = ProjectFiles.versions(path)
        XCTAssertEqual(v.count, 2)
        XCTAssertEqual(try ProjectFiles.load(v[0].path).name, "changed", "newest first")
        ProjectFiles.saveUndo([p, p], path: path)
        XCTAssertEqual(ProjectFiles.loadUndo(path: path).count, 2)
    }
}
