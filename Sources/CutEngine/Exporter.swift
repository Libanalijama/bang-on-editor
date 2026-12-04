import AVFoundation
import Foundation

/// Builds an AVFoundation composition from the timeline. The player and the export use the
/// same composition, so what you watch is what you get.
public enum CompositionBuilder {
    /// Short fades at every edit so a cut never clicks, even in room tone.
    public static let fade = 0.008

    public static func timescale(for a: MediaAsset) -> CMTimeScale {
        a.fpsDen == 1001 ? CMTimeScale(a.fpsNum) : 60000
    }

    public static func cmTime(_ s: Double, _ a: MediaAsset) -> CMTime {
        let ts = timescale(for: a)
        return CMTime(value: CMTimeValue((s * Double(ts)).rounded()), timescale: ts)
    }

    public struct Built {
        public var composition: AVMutableComposition
        public var audioMix: AVMutableAudioMix?
        public var renderSize: CGSize
        public var frameDuration: CMTime
        /// The source files; must stay alive as long as the composition is played or exported.
        public var sources: [AVURLAsset]
    }

    public static func build(_ project: Project) async throws -> Built {
        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw EngineError.other("Could not create the composition") }

        var cache: [String: (AVAssetTrack?, AVAssetTrack?)] = [:]
        var sources: [AVURLAsset] = []
        var cursor = CMTime.zero
        var params: AVMutableAudioMixInputParameters? = AVMutableAudioMixInputParameters(track: aTrack)
        var renderSize = CGSize(width: 1920, height: 1080)
        var frameDuration = CMTime(value: 1001, timescale: 60000)
        var transformSet = false

        func tracks(_ asset: MediaAsset) async throws -> (AVAssetTrack?, AVAssetTrack?) {
            if let c = cache[asset.id] { return c }
            let av = AVURLAsset(url: URL(fileURLWithPath: asset.path), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let v = try await av.loadTracks(withMediaType: .video).first
            let a = try await av.loadTracks(withMediaType: .audio).first
            cache[asset.id] = (v, a)
            sources.append(av)
            return (v, a)
        }
        for clip in project.clips {
            guard let asset = project.asset(clip.assetId) else { continue }
            // Multicam: picture from the chosen angle, sound from the sound angle.
            let vAsset = project.asset(clip.videoAsset) ?? asset
            let (_, srcA) = try await tracks(asset)
            let (srcV, _) = try await tracks(vAsset)
            let start = cmTime(clip.srcIn, asset)
            let dur = cmTime(clip.srcOut, asset) - start
            guard dur > .zero else { continue }
            let range = CMTimeRange(start: start, duration: dur)
            let vRange = CMTimeRange(start: cmTime(clip.videoStart, vAsset), duration: dur)
            if let srcV {
                try vTrack.insertTimeRange(vRange, of: srcV, at: cursor)
                if !transformSet {
                    vTrack.preferredTransform = try await srcV.load(.preferredTransform)
                    renderSize = CGSize(width: asset.width, height: asset.height)
                    frameDuration = CMTime(value: CMTimeValue(asset.fpsDen), timescale: CMTimeScale(asset.fpsNum))
                    transformSet = true
                }
            }
            if let srcA {
                try aTrack.insertTimeRange(range, of: srcA, at: cursor)
                let f = CMTime(seconds: min(fade, dur.seconds / 4), preferredTimescale: 48000)
                params?.setVolumeRamp(fromStartVolume: 0, toEndVolume: 1, timeRange: CMTimeRange(start: cursor, duration: f))
                params?.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0, timeRange: CMTimeRange(start: cursor + dur - f, duration: f))
            } else {
                params = params ?? AVMutableAudioMixInputParameters(track: aTrack)
            }
            cursor = cursor + dur
        }
        let mix = AVMutableAudioMix()
        if let params { mix.inputParameters = [params] }
        return Built(composition: comp, audioMix: mix, renderSize: renderSize, frameDuration: frameDuration, sources: sources)
    }
}

public enum Exporter {
    public enum Preset {
        case hevcHigh, h264High, proResMaster
        var avPreset: String {
            switch self {
            case .hevcHigh: return AVAssetExportPresetHEVCHighestQuality
            case .h264High: return AVAssetExportPresetHighestQuality
            case .proResMaster: return AVAssetExportPresetAppleProRes422LPCM
            }
        }
        public var label: String {
            switch self {
            case .hevcHigh: return "HEVC, full resolution"
            case .h264High: return "H.264, full resolution"
            case .proResMaster: return "ProRes 422 master"
            }
        }
    }

    /// Renders the timeline at the source's own resolution and frame rate.
    public static func exportMovie(_ project: Project, to path: String, preset: Preset, progress: @escaping (Float) -> Void) async throws {
        let built = try await CompositionBuilder.build(project)
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: url)
        guard let session = AVAssetExportSession(asset: built.composition, presetName: preset.avPreset) else {
            throw EngineError.other("This Mac can't export with \(preset.label)")
        }
        session.audioMix = built.audioMix
        session.outputURL = url
        session.outputFileType = .mov
        session.shouldOptimizeForNetworkUse = false

        let timer = Task {
            while !Task.isCancelled {
                progress(session.progress)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { c.resume() }
        }
        timer.cancel()
        withExtendedLifetime(built.sources) {}
        progress(1)
        if session.status != .completed {
            throw EngineError.other("Export failed: \(session.error?.localizedDescription ?? "unknown error")")
        }
    }

    // MARK: - OpenTimelineIO

    /// Writes the edit as an OpenTimelineIO timeline (opens in DaVinci Resolve; Premiere via its OTIO importer).
    /// Source ranges use the camera's own timecode so the clips relink to the original files.
    public static func writeOTIO(_ project: Project, to path: String) throws {
        func rt(_ frames: Double, _ rate: Double) -> [String: Any] {
            ["OTIO_SCHEMA": "RationalTime.1", "rate": rate, "value": frames]
        }
        func clips(kind: String) -> [[String: Any]] {
            project.clips.enumerated().compactMap { (i, c) -> [String: Any]? in
                // Multicam: the video track takes the chosen angle; the audio track the sound angle.
                guard let a = project.asset(kind == "Video" ? c.videoAsset : c.assetId) else { return nil }
                let rate = a.fps
                let tc0 = Double(a.startTimecodeFrames ?? 0)
                let inF = ((kind == "Video" ? c.videoStart : c.srcIn) / a.frameDuration).rounded() + tc0
                let durF = (c.duration / a.frameDuration).rounded()
                let availF = (a.duration / a.frameDuration).rounded()
                return [
                    "OTIO_SCHEMA": "Clip.2",
                    "name": "\(a.fileName) \(i + 1)",
                    "source_range": ["OTIO_SCHEMA": "TimeRange.1", "start_time": rt(inF, rate), "duration": rt(durF, rate)],
                    "media_references": [
                        "DEFAULT_MEDIA": [
                            "OTIO_SCHEMA": "ExternalReference.1",
                            "target_url": URL(fileURLWithPath: a.path).absoluteString,
                            "available_range": ["OTIO_SCHEMA": "TimeRange.1", "start_time": rt(tc0, rate), "duration": rt(availF, rate)],
                            "metadata": [:] as [String: Any],
                        ] as [String: Any],
                    ],
                    "active_media_reference_key": "DEFAULT_MEDIA",
                    "effects": [] as [Any], "markers": [] as [Any], "enabled": true,
                    "metadata": ["bang_on_editor": ["clip_id": c.id]],
                ]
            }
        }
        func track(_ name: String, _ kind: String) -> [String: Any] {
            ["OTIO_SCHEMA": "Track.1", "name": name, "kind": kind, "children": clips(kind: kind),
             "effects": [] as [Any], "markers": [] as [Any], "enabled": true, "metadata": [:] as [String: Any], "source_range": NSNull()]
        }
        let timeline: [String: Any] = [
            "OTIO_SCHEMA": "Timeline.1",
            "name": project.name,
            "global_start_time": NSNull(),
            "metadata": [:] as [String: Any],
            "tracks": ["OTIO_SCHEMA": "Stack.1", "name": "tracks", "children": [track("V1", "Video"), track("A1", "Audio")],
                       "effects": [] as [Any], "markers": [] as [Any], "enabled": true, "metadata": [:] as [String: Any], "source_range": NSNull()],
        ]
        let data = try JSONSerialization.data(withJSONObject: timeline, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: path))
    }
}
