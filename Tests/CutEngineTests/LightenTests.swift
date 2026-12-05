import XCTest
@testable import CutEngine

/// Real-file check: a ProRes 4444 graphic re-encoded as HEVC with alpha keeps its transparency.
final class LightenTests: XCTestCase {
    func testHEVCAlphaKeepsTransparency() async throws {
        let path = ProcessInfo.processInfo.environment["BOE_LIGHTEN_SAMPLE"] ?? ""
        try XCTSkipUnless(FileManager.default.fileExists(atPath: path), "set BOE_LIGHTEN_SAMPLE to a ProRes 4444 render")
        let before = try FileManager.default.attributesOfItem(atPath: path)[.size] as! Int
        let ref = path + ".ref.mov"
        try? FileManager.default.removeItem(atPath: ref)
        try FileManager.default.copyItem(atPath: path, toPath: ref)
        await GraphicStudio.lighten(path)
        let after = try FileManager.default.attributesOfItem(atPath: path)[.size] as! Int
        print("LIGHTEN \(before) -> \(after) bytes")
        XCTAssertLessThan(after, before / 3)
        let ok = await GraphicStudio.hasAlpha(path, reference: ref)
        XCTAssertTrue(ok)
    }
}
