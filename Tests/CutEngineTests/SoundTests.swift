import AVFoundation
import XCTest
@testable import CutEngine

/// Stage 7: music and effects pinned to the story, ducking under speech, captions.
final class SoundTests: XCTestCase {
    func withSounds() -> (Project, [String: MediaAnalysis]) {
        let (p0, a) = EditAgentTests().fixture()
        var p = p0
        p.soundFiles = [SoundFile(path: "/tmp/song.mp3", duration: 300), SoundFile(path: "/tmp/ding.wav", duration: 0.8)]
        return (p, [a.assetId: a])
    }

    func testSpeechSpansCloseShortGapsOnly() {
        let (p, an) = withSounds()
        let s = Sound.speech(p, an, gap: 0)
        XCTAssertEqual(s.count, 5, "five phrases, each its own span")
        XCTAssertEqual(Sound.speech(p, an).count, 1, "the tight cut took the pauses out, so the music stays down throughout")
        for (x, y) in zip(s, s.dropFirst()) { XCTAssertLessThan(x.upperBound, y.lowerBound) }
    }

    func testMusicDipsUnderSpeechAndComesBackBetween() {
        let s = SoundClip(kind: .music, path: "/tmp/song.mp3", duration: 20, anchorAsset: "a", anchorSource: 0)
        let prm = AVMutableAudioMixInputParameters()
        Sound.automate(prm, s, start: 0, length: 20, speech: [4...6, 10...12])
        func vol(_ t: Double) -> Float {
            var a: Float = -1, b: Float = -1, r = CMTimeRange()
            guard prm.getVolumeRamp(for: CMTime(seconds: t, preferredTimescale: 60000), startVolume: &a, endVolume: &b, timeRange: &r) else { return -1 }
            let f = Float((t - r.start.seconds) / max(1e-6, r.duration.seconds))
            return a + (b - a) * f
        }
        let up = Sound.linear(-6), down = Sound.linear(-20)
        XCTAssertEqual(vol(2.5), up, accuracy: 0.01, "full music level before anyone talks")
        XCTAssertEqual(vol(5), down, accuracy: 0.01, "14 dB down under speech")
        XCTAssertEqual(vol(8), up, accuracy: 0.01, "back up in the gap")
        XCTAssertEqual(vol(11), down, accuracy: 0.01)
        XCTAssertLessThan(vol(0.3), up * 0.5, "fades in")
        XCTAssertLessThan(vol(19.5), up * 0.5, "fades out")
    }

    func testAskLaysMusicAndAnEffectThatFollowTheEdit() {
        let (p, an) = withSounds()
        let out = EditAgent.apply([.init(op: "music", clip: 1), .init(op: "sfx", index: 2, clip: 2), .init(op: "loudness", lufs: -16)],
                                  to: p, analyses: an)
        XCTAssertEqual(out.project.sounds.map(\.kind), [SoundClip.Kind.music, .sfx], "\(out.rejected)")
        XCTAssertEqual(out.project.mix.loudness, -16)
        let placed = out.project.placedSounds
        XCTAssertEqual(placed.count, 2)
        XCTAssertGreaterThan(placed[0].sound.duration, 5, "music covers the talking")
        XCTAssertEqual(placed[1].sound.duration, 0.8, accuracy: 1e-6, "an effect plays whole")
        let back = try! JSONDecoder().decode(Project.self, from: JSONEncoder().encode(out.project))
        XCTAssertEqual(back.sounds, out.project.sounds)
        XCTAssertEqual(back.mix, out.project.mix)
    }

    func testCaptionCuesAndSRT() {
        let (p, an) = withSounds()
        XCTAssertEqual(Captions.cues(p, an).count, 2, "31 characters fit one cue")
        let cues = Captions.cues(p, an, maxChars: 8)
        XCTAssertEqual(cues.count, 5)
        for (x, y) in zip(cues, cues.dropFirst()) { XCTAssertLessThanOrEqual(x.end, y.start) }
        let srt = Captions.srt(cues)
        XCTAssertTrue(srt.hasPrefix("1\n00:00:0"))
        XCTAssertTrue(srt.contains(" --> ") && srt.contains("phrase4"))
    }

    func testAskCaptionsCoverTheWholeEditPastSixtySeconds() {
        let (p, an) = withSounds()
        let out = EditAgent.apply([.init(op: "captions", brief: "MrBeast style")], to: p, analyses: an)
        let g = out.project.graphics.first
        XCTAssertEqual(g?.captions, true)
        XCTAssertEqual(out.graphicJobs, g.map { [$0.id] })
        XCTAssertGreaterThan(g?.duration ?? 0, 8)
    }
}
