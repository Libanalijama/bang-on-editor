import AVFoundation
import Foundation

public enum MediaProbe {
    /// Reads duration, frame rate, size and source timecode of a camera file.
    public static func probe(path: String) async throws -> MediaAsset {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { throw EngineError.badMedia("File not found: \(path)") }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration).seconds
        let vTracks = try await asset.loadTracks(withMediaType: .video)
        let aTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let v = vTracks.first else {
            // A separate sound recorder's file: no picture, synced to the cameras by its sound.
            guard !aTracks.isEmpty else { throw EngineError.badMedia("No video or sound in \(url.lastPathComponent)") }
            return MediaAsset(id: stableId(for: path), path: path, duration: duration, fpsNum: 30, fpsDen: 1,
                              width: 0, height: 0, hasAudio: true, startTimecodeFrames: nil, startTimecode: nil)
        }

        let size = try await v.load(.naturalSize)
        let transform = try await v.load(.preferredTransform)
        let shown = size.applying(transform)
        let rate = try await v.load(.nominalFrameRate)
        let minDur = try await v.load(.minFrameDuration)
        let (num, den) = frameRateRatio(nominal: Double(rate), minFrameDuration: minDur)

        var tcFrames: Int? = nil
        var tcString: String? = nil
        if let ffprobe = Tools.find("ffprobe") {
            let r = try? run(ffprobe, ["-v", "error", "-show_entries", "stream_tags=timecode:format_tags=timecode",
                                      "-of", "default=nw=1:nk=1", path], timeout: 20)
            if let line = r?.stdout.split(separator: "\n").first(where: { $0.contains(":") || $0.contains(";") }) {
                tcString = String(line)
                tcFrames = timecodeToFrames(String(line), nominalFps: Int((Double(num) / Double(den)).rounded()))
            }
        }

        return MediaAsset(id: stableId(for: path), path: path, duration: duration, fpsNum: num, fpsDen: den,
                          width: Int(abs(shown.width)), height: Int(abs(shown.height)),
                          hasAudio: !aTracks.isEmpty, startTimecodeFrames: tcFrames, startTimecode: tcString)
    }

    /// 59.94 → 60000/1001, 29.97 → 30000/1001, 23.976 → 24000/1001, otherwise whole numbers.
    static func frameRateRatio(nominal: Double, minFrameDuration: CMTime) -> (Int, Int) {
        let r = minFrameDuration.isValid && minFrameDuration.seconds > 0 ? 1 / minFrameDuration.seconds : nominal
        let best = r > 0 ? r : nominal
        for whole in [24, 25, 30, 48, 50, 60, 120] {
            let ntsc = Double(whole) * 1000 / 1001
            if abs(best - ntsc) < 0.02 { return (whole * 1000, 1001) }
            if abs(best - Double(whole)) < 0.02 { return (whole, 1) }
        }
        return (Int((best * 1000).rounded()), 1000)
    }

    static func timecodeToFrames(_ tc: String, nominalFps: Int) -> Int? {
        let parts = tc.split(whereSeparator: { $0 == ":" || $0 == ";" }).compactMap { Int($0) }
        guard parts.count == 4 else { return nil }
        return ((parts[0] * 3600 + parts[1] * 60 + parts[2]) * nominalFps) + parts[3]
    }

    /// Same file → same id, so analysis caches survive re-imports.
    static func stableId(for path: String) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let safe = name.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        return "\(safe)_\(String(size, radix: 36))"
    }
}

/// Clips that can't share a timeline with the first one: a different shape (e.g. vertical) or frame rate.
public enum MediaCheck {
    public static func mismatched(_ media: [MediaAsset], order: [String]) -> [MediaAsset] {
        let ordered = order.compactMap { id in media.first { $0.id == id } }
        guard let ref = ordered.first(where: { !$0.isAudioOnly && $0.width >= $0.height }) ?? ordered.first(where: { !$0.isAudioOnly }) else { return [] }
        return ordered.filter { why($0, against: ref) != nil && $0.id != ref.id }
    }

    public static func why(_ m: MediaAsset, against ref: MediaAsset?) -> String? {
        guard let ref, !m.isAudioOnly else { return nil }
        if (m.width > m.height) != (ref.width > ref.height) { return "\(m.width)×\(m.height) is a different shape from \(ref.width)×\(ref.height)" }
        if abs(m.fps - ref.fps) > 0.01 { return String(format: "%.2f fps, the edit is %.2f fps", m.fps, ref.fps) }
        return nil
    }
}
