import AVFoundation
import QuartzCore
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

    /// Cards that follow each other (gap under 0.1 s) share one speaker-box window, so the box stays put between them
    /// instead of growing back to full frame and shrinking again.
    public static func mergeCardWindows(_ ws: [(from: Double, to: Double)]) -> [(from: Double, to: Double)] {
        var out: [(from: Double, to: Double)] = []
        for w in ws.sorted(by: { $0.from < $1.from }) {
            if let last = out.last, w.from - last.to < 0.1 { out[out.count - 1].to = max(last.to, w.to) } else { out.append(w) }
        }
        return out
    }

    public struct Built {
        public var composition: AVMutableComposition
        public var audioMix: AVMutableAudioMix?
        public var videoComposition: AVMutableVideoComposition?
        public var renderSize: CGSize
        public var frameDuration: CMTime
        /// The source files; must stay alive as long as the composition is played or exported.
        public var sources: [AVURLAsset]
    }

    /// One piece of the timeline as it plays: its picture and sound ranges (which can reach past the cut,
    /// for dissolves and J/L cuts) and where they sit on the timeline.
    public struct Piece {
        public var clip: Clip
        public var start: Double            // timeline start of the cut-in point
        public var dissolveIn: Double, dissolveOut: Double
        public var leadIn: Double, leadOut: Double   // sound edges moved earlier by these (J > 0, L < 0)
        public var videoFrom: Double { start - dissolveIn / 2 }
        public var videoTo: Double { start + clip.duration + dissolveOut / 2 }
        public var audioFrom: Double { start - leadIn }
        public var audioTo: Double { start + clip.duration - leadOut }
    }

    /// Works out every cut's dissolve and sound offset, limited by the footage there is either side of the
    /// cut and by the length of the shots, so nothing reaches outside a file or past the next cut.
    public static func pieces(_ p: Project) -> [Piece] {
        var out: [Piece] = []
        var t = 0.0
        for (i, c) in p.clips.enumerated() {
            out.append(Piece(clip: c, start: t, dissolveIn: 0, dissolveOut: 0, leadIn: 0, leadOut: 0))
            t += c.duration
        }
        for i in out.indices.dropFirst() {
            guard let st = p.style(at: i) else { continue }
            let a = out[i - 1].clip, b = out[i].clip
            let room = min(a.duration, b.duration)
            if st.dissolve > 0, let va = p.asset(a.videoAsset), let vb = p.asset(b.videoAsset) {
                let tail = va.duration - (a.videoStart + a.duration), head = b.videoStart
                let d = min(st.dissolve, room * 0.8, 2 * tail, 2 * head)
                if d >= 0.04 { out[i].dissolveIn = d; out[i - 1].dissolveOut = d }
            }
            if st.audioLead != 0, let aa = p.asset(a.assetId) {
                // J: b's sound starts early (needs b's source before its in-point); L: a's sound runs on.
                let lead = st.audioLead > 0 ? min(st.audioLead, b.srcIn, a.duration - 0.1)
                                            : -min(-st.audioLead, aa.duration - a.srcOut, b.duration - 0.1)
                if abs(lead) >= 0.04 { out[i].leadIn = lead; out[i - 1].leadOut = lead }
            }
        }
        return out
    }

    /// `speech` (timeline spans where someone talks) lets music dip under the voices.
    /// With `proxies`, picture comes from the light proxy files where there are some (sound always from the originals).
    /// With `liveGraphics`, graphics drawn live by the editor (from their own files) are left out of the picture.
    public static func build(_ project: Project, speech: [ClosedRange<Double>] = [], proxies: Bool = false,
                             liveGraphics: Set<String> = [], burn: SubtitleBurn? = nil) async throws -> Built {
        let comp = AVMutableComposition()
        func track(_ t: AVMediaType) throws -> AVMutableCompositionTrack {
            guard let x = comp.addMutableTrack(withMediaType: t, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw EngineError.other("Could not create the composition")
            }
            return x
        }
        // Picture alternates between two tracks so a dissolve has both shots at once; B-roll goes on top.
        let vTracks = [try track(.video), try track(.video)], oTrack = try track(.video)
        let aTracks = [try track(.audio), try track(.audio)], oaTrack = try track(.audio)

        var cache: [String: (AVAssetTrack?, AVAssetTrack?, CGAffineTransform, CGSize)] = [:]
        var sources: [AVURLAsset] = []
        func tracks(_ asset: MediaAsset) async throws -> (AVAssetTrack?, AVAssetTrack?, CGAffineTransform, CGSize) {
            if let c = cache[asset.id] { return c }
            let av = AVURLAsset(url: URL(fileURLWithPath: asset.path), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            var v = try await av.loadTracks(withMediaType: .video).first
            if proxies, let px = project.proxies[asset.id], FileManager.default.fileExists(atPath: px) {
                let pav = AVURLAsset(url: URL(fileURLWithPath: px), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                if let pv = try? await pav.loadTracks(withMediaType: .video).first {
                    // The frame size stays the original's; the proxy is scaled up to fill it.
                    if cache["size:" + asset.id] == nil, let ov = v {
                        cache["size:" + asset.id] = (nil, nil, try await ov.load(.preferredTransform), try await ov.load(.naturalSize))
                    }
                    v = pv; sources.append(pav)
                }
            }
            let a = try await av.loadTracks(withMediaType: .audio).first
            let tf = try await v?.load(.preferredTransform) ?? .identity
            let size = try await v?.load(.naturalSize) ?? .zero
            cache[asset.id] = (v, a, tf, size)
            sources.append(av)
            return (v, a, tf, size)
        }
        func ct(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60000) }

        let ps = pieces(project)
        var renderSize = CGSize(width: 1920, height: 1080)
        var frameDuration = CMTime(value: 1001, timescale: 60000)
        if let first = ps.lazy.compactMap({ project.asset($0.clip.videoAsset) }).first(where: { !$0.isAudioOnly }) ?? project.pictureAsset {
            var (_, _, tf, size) = try await tracks(first)
            if let o = cache["size:" + first.id] { tf = o.2; size = o.3 }
            let r = size.applying(tf)
            renderSize = CGSize(width: abs(r.width), height: abs(r.height))
            frameDuration = CMTime(value: CMTimeValue(first.fpsDen), timescale: CMTimeScale(first.fpsNum))
        }
        // Each layer: which track, its time range on the timeline and the transform that fits it to the frame.
        struct Layer { var track: AVMutableCompositionTrack; var from: Double; var to: Double; var tf: CGAffineTransform; var fadeOut: Double; var top: Bool; var z = 0; var asset: String? = nil; var effect: String? = nil; var motion: EffectControls? = nil; var mOffset = 0.0 }
        var layers: [Layer] = []
        func fit(_ tf: CGAffineTransform, _ size: CGSize) -> CGAffineTransform {
            let r = CGRect(origin: .zero, size: size).applying(tf)
            guard r.width > 0, r.height > 0 else { return tf }
            let k = min(renderSize.width / r.width, renderSize.height / r.height)
            let moved = tf.concatenating(CGAffineTransform(translationX: -r.minX, y: -r.minY)).concatenating(CGAffineTransform(scaleX: k, y: k))
            return moved.concatenating(CGAffineTransform(translationX: (renderSize.width - r.width * k) / 2, y: (renderSize.height - r.height * k) / 2))
        }
        var mixParams: [AVMutableAudioMixInputParameters] = aTracks.map { AVMutableAudioMixInputParameters(track: $0) }
        let oaParams = AVMutableAudioMixInputParameters(track: oaTrack)
        var extraOverlayParams: [AVMutableAudioMixInputParameters] = []
        let fadeLen = fade

        for (i, pc) in ps.enumerated() {
            guard let asset = project.asset(pc.clip.assetId), let vAsset = project.asset(pc.clip.videoAsset) else { continue }
            let (_, srcA, _, _) = try await tracks(asset)
            let (srcV, _, tf, size) = try await tracks(vAsset)
            let vt = vTracks[i % 2], at = aTracks[i % 2]
            if let srcV, pc.videoTo > pc.videoFrom {
                let s = pc.clip.videoStart - pc.dissolveIn / 2
                try vt.insertTimeRange(CMTimeRange(start: ct(s), duration: ct(pc.videoTo - pc.videoFrom)), of: srcV, at: ct(pc.videoFrom))
                layers.append(Layer(track: vt, from: pc.videoFrom, to: pc.videoTo, tf: fit(tf, size), fadeOut: pc.dissolveOut, top: false, asset: vAsset.id, effect: project.effect(of: pc.clip),
                                    motion: project.motion(of: pc.clip), mOffset: pc.clip.srcIn - pc.start))
            }
            if let srcA, pc.audioTo > pc.audioFrom {
                let s = pc.clip.srcIn - pc.leadIn
                try at.insertTimeRange(CMTimeRange(start: ct(s), duration: ct(pc.audioTo - pc.audioFrom)), of: srcA, at: ct(pc.audioFrom))
                let f = min(fadeLen, (pc.audioTo - pc.audioFrom) / 4)
                mixParams[i % 2].setVolumeRamp(fromStartVolume: 0, toEndVolume: 1, timeRange: CMTimeRange(start: ct(pc.audioFrom), duration: ct(f)))
                mixParams[i % 2].setVolumeRamp(fromStartVolume: 1, toEndVolume: 0, timeRange: CMTimeRange(start: ct(pc.audioTo - f), duration: ct(f)))
            }
        }
        let total = ps.last.map { $0.start + $0.clip.duration } ?? 0
        // B-roll in time order (an insert before an existing piece would push it later), overlapping ones on
        // tracks of their own.
        var oLanes: [(track: AVMutableCompositionTrack, end: Double)] = [(oTrack, 0)]
        var oaLanes: [(track: AVMutableCompositionTrack, end: Double)] = [(oaTrack, 0)]
        for (o, start) in project.placedOverlays.sorted(by: { $0.start < $1.start }) {
            guard let m = project.asset(o.assetId) else { continue }
            let (srcV, srcA, tf, size) = try await tracks(m)
            let len = min(o.duration, total - start)
            guard len > 0.04 else { continue }
            if let srcV {
                let lane: Int
                if let i = oLanes.firstIndex(where: { $0.end <= start + 1e-6 }) { lane = i } else { oLanes.append((try track(.video), 0)); lane = oLanes.count - 1 }
                if (try? oLanes[lane].track.insertTimeRange(CMTimeRange(start: ct(o.srcIn), duration: ct(len)), of: srcV, at: ct(start))) != nil {
                    oLanes[lane].end = start + len
                    layers.append(Layer(track: oLanes[lane].track, from: start, to: start + len, tf: fit(tf, size), fadeOut: 0, top: true,
                                        z: o.videoTrack - 1, effect: o.effect, motion: o.motion, mOffset: o.srcIn - start))
                }
            }
            if let srcA, o.volume > 0 {
                let lane: Int
                if let i = oaLanes.firstIndex(where: { $0.end <= start + 1e-6 }) { lane = i } else { oaLanes.append((try track(.audio), 0)); lane = oaLanes.count - 1 }
                if (try? oaLanes[lane].track.insertTimeRange(CMTimeRange(start: ct(o.srcIn), duration: ct(len)), of: srcA, at: ct(start))) != nil {
                    oaLanes[lane].end = start + len
                    let params = lane == 0 ? oaParams : AVMutableAudioMixInputParameters(track: oaLanes[lane].track)
                    params.setVolume(o.volume, at: ct(start))
                    if lane > 0 { extraOverlayParams.append(params) }
                }
            }
        }
        // Music and sound effects: tracks of their own (a new one where two overlap), levels automated.
        var sTracks: [(track: AVMutableCompositionTrack, end: Double, params: AVMutableAudioMixInputParameters)] = []
        for (s, start) in project.placedSounds.sorted(by: { $0.start < $1.start }) {
            guard FileManager.default.fileExists(atPath: s.path) else { continue }
            let av = AVURLAsset(url: URL(fileURLWithPath: s.path))
            guard let srcA = try await av.loadTracks(withMediaType: .audio).first else { continue }
            sources.append(av)
            let fileLen = try await av.load(.duration).seconds
            let len = min(s.duration, fileLen - s.srcIn, total - start)
            guard len > 0.02 else { continue }
            let lane: Int
            if let i = sTracks.firstIndex(where: { $0.end <= start + 1e-6 }) { lane = i } else {
                let t = try track(.audio)
                sTracks.append((t, 0, AVMutableAudioMixInputParameters(track: t))); lane = sTracks.count - 1
            }
            try sTracks[lane].track.insertTimeRange(CMTimeRange(start: ct(s.srcIn), duration: ct(len)), of: srcA, at: ct(start))
            sTracks[lane].end = start + len
            Sound.automate(sTracks[lane].params, s, start: start, length: len, speech: speech)
        }
        // Graphics: rendered with transparency, on top of everything; overlapping ones get tracks of their own.
        var gTracks: [(track: AVMutableCompositionTrack, end: Double)] = []
        for (g, start) in project.placedGraphics.sorted(by: { $0.start < $1.start }) {
            guard g.status == .ready, !liveGraphics.contains(g.id), let path = g.movie, FileManager.default.fileExists(atPath: path) else { continue }
            let av = AVURLAsset(url: URL(fileURLWithPath: path))
            guard let srcV = try await av.loadTracks(withMediaType: .video).first else { continue }
            sources.append(av)
            let movieLen = try await av.load(.duration).seconds
            let len = min(g.duration, total - start)
            guard len > 0.04 else { continue }
            let lane: Int
            if let i = gTracks.firstIndex(where: { $0.end <= start + 1e-6 }) { lane = i } else { gTracks.append((try track(.video), 0)); lane = gTracks.count - 1 }
            if len > movieLen + 0.04, movieLen > 0.1 {
                // Made longer than its render: it plays in, freezes on the last moment it is fully on, then plays its exit.
                let fd = min(1.0 / 30, movieLen / 2)
                let h = min(max(fd, GraphicHold.holdPoint(path)), movieLen - fd), extra = len - movieLen
                let tr = gTracks[lane].track
                try tr.insertTimeRange(CMTimeRange(start: .zero, duration: ct(h)), of: srcV, at: ct(start))
                try tr.insertTimeRange(CMTimeRange(start: ct(h), duration: ct(fd)), of: srcV, at: ct(start + h))
                tr.scaleTimeRange(CMTimeRange(start: ct(start + h), duration: ct(fd)), toDuration: ct(extra))
                try tr.insertTimeRange(CMTimeRange(start: ct(h), duration: ct(movieLen - h)), of: srcV, at: ct(start + h + extra))
            } else {
                try gTracks[lane].track.insertTimeRange(CMTimeRange(start: .zero, duration: ct(min(len, movieLen))), of: srcV, at: ct(start))
            }
            gTracks[lane].end = start + len
            let size = try await srcV.load(.naturalSize)
            var gtf = fit(.identity, size)
            if let n = g.nudge, !n.isIdentity {
                // Grown around the frame's centre, then moved.
                let c = CGPoint(x: renderSize.width / 2, y: renderSize.height / 2)
                gtf = gtf.concatenating(CGAffineTransform(translationX: -c.x, y: -c.y)).concatenating(CGAffineTransform(scaleX: n.scale, y: n.scale))
                    .concatenating(CGAffineTransform(translationX: c.x + n.x * renderSize.width, y: c.y + n.y * renderSize.height))
            }
            layers.append(Layer(track: gTracks[lane].track, from: start, to: start + len, tf: gtf, fadeOut: 0, top: true, z: 100 + lane))
        }
        // Instructions: split the timeline at every layer edge; in each stretch, B-roll on top, then the
        // outgoing shot of a dissolve (fading out), then the incoming one.
        var edges = Set([0.0, total])
        for l in layers { edges.insert(max(0, l.from)); edges.insert(min(total, l.to)) }
        let punches = project.placedPunches
        for z in punches where z.start > 0 && z.start < total {
            edges.insert(z.start)
            // Ramps are drawn as short straight pieces (15 a second) so the easing reads as a curve.
            if z.punch.ramp > 0.01 {
                var t = z.start
                while t < min(total, z.start + z.punch.ramp) { t += 1.0 / 15; edges.insert(min(total, min(t, z.start + z.punch.ramp))) }
            }
        }
        // Edges snapped to the composition's own ticks: two edges a hair apart would otherwise leave a
        // skipped sliver, a gap AVFoundation refuses ("The video could not be composed", -11841).
        var cuts = Set(edges.filter { $0 >= 0 && $0 <= total }.map { ($0 * 600).rounded() / 600 }).sorted()
        // The last stretch runs to the composition's real end: tracks inserted at their own timescale can end a
        // fraction of a tick past the snapped total, and an uncovered sliver at the end fails the same way.
        let end = max(total, comp.duration.seconds)
        if let last = cuts.last, last < end { if end - last < 1.0 / 600 { cuts[cuts.count - 1] = end } else { cuts.append(end) } }
        var instructions: [AVVideoCompositionInstructionProtocol] = []
        // The editor's own compositor grades the footage and burns in subtitles; otherwise AVFoundation's.
        let moves = project.placedTransitions.filter { Transition.kinds.contains($0.transition.kind) }
            .map { (at: $0.at, kind: $0.transition.kind, duration: $0.transition.duration) }
        // Card graphics shrink the speaker into a box while they are up.
        let cardsRaw = project.placedGraphics.filter { $0.graphic.layout == "card" && $0.graphic.movie != nil && !liveGraphics.contains($0.graphic.id) }
            .map { (from: $0.start, to: $0.start + $0.graphic.duration) }
        let cards = CompositionBuilder.mergeCardWindows(cardsRaw)
        let grading = project.grade.isActive || burn != nil || !moves.isEmpty || layers.contains { $0.effect != nil || $0.motion != nil } || !cards.isEmpty
        for (a, b) in zip(cuts, cuts.dropFirst()) {
            let mid = (a + b) / 2
            let here = layers.filter { $0.from <= mid && $0.to > mid }
                .sorted { x, y in x.z != y.z ? x.z > y.z : x.from < y.from }   // top first, then the earlier (outgoing) shot
            let range = CMTimeRange(start: ct(a), end: b >= end ? CMTimeMaximum(ct(b), comp.duration) : ct(b))
            var g: GradedInstruction?
            if grading {
                let gi = GradedInstruction(); g = gi
                gi.grade = project.grade
                gi.burn = burn
                if project.grade.isActive { for l in here where l.z == 0 { if let id = l.asset { gi.graded[l.track.trackID] = id } } }
                for l in here { if let fx = l.effect { gi.effects[l.track.trackID] = fx } }
                for l in here { if let m = l.motion, !m.isIdentity { gi.motions[l.track.trackID] = (m, l.mOffset) } }
                gi.transitions = moves.filter { $0.at + $0.duration / 2 > a && $0.at - $0.duration / 2 < b }
                if let w = cards.first(where: { $0.from <= mid && $0.to > mid }) {
                    gi.pipTracks = Set(here.filter { !$0.top }.map { $0.track.trackID }); gi.pipFrom = w.from; gi.pipTo = w.to
                }
            }
            let lis: [AVVideoCompositionLayerInstruction] = here.map { l in
                let li = AVMutableVideoCompositionLayerInstruction(assetTrack: l.track)
                // Punch-ins zoom the story picture only (not B-roll or graphics).
                if l.z == 0, !punches.isEmpty {
                    let z0 = project.zoom(at: a, punches), z1 = project.zoom(at: b - 1e-4, punches)
                    let t0 = l.tf.concatenating(Punches.transform(z0, renderSize: renderSize))
                    if abs(z0.0 - z1.0) > 1e-4 {
                        li.setTransformRamp(fromStart: t0, toEnd: l.tf.concatenating(Punches.transform(z1, renderSize: renderSize)), timeRange: range)
                    } else { li.setTransform(t0, at: ct(a)) }
                } else { li.setTransform(l.tf, at: ct(a)) }
                if !l.top, l.fadeOut > 0, here.filter({ !$0.top }).count > 1, l.to - l.fadeOut <= a + 1e-6 {
                    let s0 = l.to - l.fadeOut
                    let o0 = Float(1 - (a - s0) / l.fadeOut), o1 = Float(1 - (b - s0) / l.fadeOut)
                    li.setOpacityRamp(fromStartOpacity: max(0, o0), toEndOpacity: max(0, o1), timeRange: range)
                }
                return li
            }
            if let g {
                g.timeRange = range; g.layerInstructions = lis
                instructions.append(g)
            } else {
                let ins = AVMutableVideoCompositionInstruction()
                ins.timeRange = range; ins.layerInstructions = lis
                instructions.append(ins)
            }
        }
        let vc = AVMutableVideoComposition()
        vc.renderSize = renderSize
        vc.frameDuration = frameDuration
        vc.instructions = instructions
        if grading { vc.customVideoCompositorClass = GradingCompositor.self }
        let mix = AVMutableAudioMix()
        mix.inputParameters = mixParams + [oaParams] + extraOverlayParams + sTracks.map(\.params)
        return Built(composition: comp, audioMix: mix, videoComposition: instructions.isEmpty ? nil : vc,
                     renderSize: renderSize, frameDuration: frameDuration, sources: sources)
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
    /// Renders the edit. With `speech`, music ducks under the voices; then the file is brought to the
    /// project's loudness target (if set). Returns a note on the loudness pass.
    @discardableResult
    public static func exportMovie(_ project: Project, to path: String, preset: Preset, speech: [ClosedRange<Double>] = [],
                                   subtitles cues: [Captions.Cue] = [],
                                   progress: @escaping (Float) -> Void) async throws -> String? {
        // Plain subtitles are drawn into the frame by the compositor (Core Animation burn-in turns frames white here).
        var burn: SubtitleBurn?
        if let style = project.subtitles, !cues.isEmpty {
            let size = try await CompositionBuilder.build(project).renderSize
            burn = SubtitleBurn(cues: cues, style: style, renderSize: size)
        }
        let built = try await CompositionBuilder.build(project, speech: speech, burn: burn)
        let vc = built.videoComposition
        if ProcessInfo.processInfo.environment["BOE_VALIDATE"] != nil, let vc {
            final class V: NSObject, AVVideoCompositionValidationHandling {
                func videoComposition(_ c: AVVideoComposition, shouldContinueValidatingAfterFindingInvalidValueForKey k: String) -> Bool { print("INVALID key", k); return true }
                func videoComposition(_ c: AVVideoComposition, shouldContinueValidatingAfterFindingEmptyTimeRange r: CMTimeRange) -> Bool { print("EMPTY", r.start.seconds, r.end.seconds); return true }
                func videoComposition(_ c: AVVideoComposition, shouldContinueValidatingAfterFindingInvalidTimeRangeIn i: any AVVideoCompositionInstructionProtocol) -> Bool { print("BAD RANGE", i.timeRange.start.seconds, i.timeRange.end.seconds); return true }
                func videoComposition(_ c: AVVideoComposition, shouldContinueValidatingAfterFindingInvalidTrackIDIn i: any AVVideoCompositionInstructionProtocol, layerInstruction l: AVVideoCompositionLayerInstruction, asset: AVAsset) -> Bool { print("BAD TRACK", l.trackID, i.timeRange.start.seconds); return true }
            }
            let ok = try await vc.isValid(for: built.composition, timeRange: CMTimeRange(start: .zero, duration: built.composition.duration), validationDelegate: V())
            print("VALID", ok,
                  "comp", built.composition.duration.seconds, "last", vc.instructions.last.map { $0.timeRange.end.seconds } ?? -1,
                  "tracks", built.composition.tracks.map { "\($0.trackID):\($0.mediaType.rawValue):\($0.timeRange.end.seconds)" })
        }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: url)
        try await ExportQueue.run(progress: progress) {
            guard let session = AVAssetExportSession(asset: built.composition, presetName: preset.avPreset) else {
                throw EngineError.other("This Mac can't export with \(preset.label)")
            }
            session.audioMix = built.audioMix
            session.videoComposition = vc
            session.outputURL = url
            session.outputFileType = .mov
            session.shouldOptimizeForNetworkUse = false
            return session
        }
        withExtendedLifetime(built.sources) {}
        if let lufs = project.mix.loudness { return try Sound.normalize(path, lufs: lufs, truePeak: project.mix.truePeak) }
        return nil
    }

    // MARK: - OpenTimelineIO

    /// Writes the edit as an OpenTimelineIO timeline (opens in DaVinci Resolve; Premiere via its OTIO importer).
    /// Source ranges use the camera's own timecode so the clips relink to the original files.
    public static func writeOTIO(_ project: Project, to path: String) throws {
        func rt(_ frames: Double, _ rate: Double) -> [String: Any] {
            ["OTIO_SCHEMA": "RationalTime.1", "rate": rate, "value": frames]
        }
        func clipItem(_ a: MediaAsset, name: String, from: Double, length: Double, id: String) -> [String: Any] {
            let rate = a.fps, tc0 = Double(a.startTimecodeFrames ?? 0)
            return [
                "OTIO_SCHEMA": "Clip.2",
                "name": name,
                "source_range": ["OTIO_SCHEMA": "TimeRange.1", "start_time": rt((from / a.frameDuration).rounded() + tc0, rate),
                                 "duration": rt((length / a.frameDuration).rounded(), rate)],
                "media_references": [
                    "DEFAULT_MEDIA": [
                        "OTIO_SCHEMA": "ExternalReference.1",
                        "target_url": URL(fileURLWithPath: a.path).absoluteString,
                        "available_range": ["OTIO_SCHEMA": "TimeRange.1", "start_time": rt(tc0, rate), "duration": rt((a.duration / a.frameDuration).rounded(), rate)],
                        "metadata": [:] as [String: Any],
                    ] as [String: Any],
                ],
                "active_media_reference_key": "DEFAULT_MEDIA",
                "effects": [] as [Any], "markers": [] as [Any], "enabled": true,
                "metadata": ["bang_on_editor": ["clip_id": id]],
            ]
        }
        let ps = CompositionBuilder.pieces(project)
        let rate0 = project.pictureAsset?.fps ?? 25
        func gap(_ s: Double) -> [String: Any] {
            ["OTIO_SCHEMA": "Gap.1", "name": "", "source_range": ["OTIO_SCHEMA": "TimeRange.1", "start_time": rt(0, rate0),
             "duration": rt((s * rate0).rounded(), rate0)], "effects": [] as [Any], "markers": [] as [Any], "enabled": true, "metadata": [:] as [String: Any]]
        }
        // V1: pictures cut at the edit points, with a dissolve where one was asked for (it uses the footage
        // either side of the cut, as in Resolve and Premiere).
        var v1: [[String: Any]] = []
        for (i, pc) in ps.enumerated() {
            guard let a = project.asset(pc.clip.videoAsset) else { continue }
            if pc.dissolveIn > 0 {
                let half = rt((pc.dissolveIn / 2 / a.frameDuration).rounded(), a.fps)
                v1.append(["OTIO_SCHEMA": "Transition.1", "name": "Cross Dissolve", "transition_type": "SMPTE_Dissolve",
                           "in_offset": half, "out_offset": half, "metadata": [:] as [String: Any]])
            }
            v1.append(clipItem(a, name: "\(a.fileName) \(i + 1)", from: pc.clip.videoStart, length: pc.clip.duration, id: pc.clip.id))
        }
        // A1: sound edges moved for J and L cuts.
        let a1: [[String: Any]] = ps.enumerated().compactMap { i, pc in
            project.asset(pc.clip.assetId).map { clipItem($0, name: "\($0.fileName) \(i + 1)", from: pc.clip.srcIn - pc.leadIn,
                                                           length: pc.audioTo - pc.audioFrom, id: pc.clip.id) }
        }
        // V2: B-roll, with gaps between.
        var v2: [[String: Any]] = [], t = 0.0
        for (o, start) in project.placedOverlays.sorted(by: { $0.start < $1.start }) {
            guard let a = project.asset(o.assetId), start >= t else { continue }
            if start > t { v2.append(gap(start - t)) }
            let len = min(o.duration, project.duration - start)
            v2.append(clipItem(a, name: a.fileName, from: o.srcIn, length: len, id: o.id))
            t = start + len
        }
        // Markers on V1, at their place in the edit.
        var markers: [[String: Any]] = project.markers.compactMap { m in
            project.timelineTime(asset: m.assetId, source: m.source).map { at in
                ["OTIO_SCHEMA": "Marker.2", "name": m.note, "color": "RED", "comment": m.note, "metadata": [:] as [String: Any],
                 "marked_range": ["OTIO_SCHEMA": "TimeRange.1", "start_time": rt((at * rate0).rounded(), rate0), "duration": rt(0, rate0)]]
            }
        }
        // V3+: graphics as their ProRes 4444 renders (transparent), so Resolve and Premiere get the real thing.
        var gLanes: [(items: [[String: Any]], end: Double)] = []
        for (g, start) in project.placedGraphics.sorted(by: { $0.start < $1.start }) {
            guard g.status == .ready, let path = g.movie else { continue }
            let len = min(g.duration, project.duration - start)
            let a = MediaAsset(id: g.id, path: path, duration: g.duration, fpsNum: GraphicStudio.fps, fpsDen: 1,
                               width: Int(project.graphicSize.width), height: Int(project.graphicSize.height),
                               hasAudio: false, startTimecodeFrames: nil, startTimecode: nil)
            let lane = gLanes.firstIndex { $0.end <= start + 1e-6 } ?? { gLanes.append(([], 0)); return gLanes.count - 1 }()
            if start > gLanes[lane].end { gLanes[lane].items.append(gap(start - gLanes[lane].end)) }
            gLanes[lane].items.append(clipItem(a, name: g.label, from: 0, length: len, id: g.id))
            gLanes[lane].end = start + len
        }
        func track(_ name: String, _ kind: String, _ children: [[String: Any]], markers: [[String: Any]] = []) -> [String: Any] {
            ["OTIO_SCHEMA": "Track.1", "name": name, "kind": kind, "children": children,
             "effects": [] as [Any], "markers": markers, "enabled": true, "metadata": [:] as [String: Any], "source_range": NSNull()]
        }
        var tracks = [track("V1", "Video", v1, markers: markers)]
        if !v2.isEmpty || !gLanes.isEmpty { tracks.append(track("V2", "Video", v2.isEmpty ? [gap(0.04)] : v2)) }
        for (i, l) in gLanes.enumerated() { tracks.append(track("V\(3 + i) Graphics", "Video", l.items)) }
        tracks.append(track("A1", "Audio", a1))
        let timeline: [String: Any] = [
            "OTIO_SCHEMA": "Timeline.1",
            "name": project.name,
            "global_start_time": NSNull(),
            "metadata": [:] as [String: Any],
            "tracks": ["OTIO_SCHEMA": "Stack.1", "name": "tracks", "children": tracks,
                       "effects": [] as [Any], "markers": [] as [Any], "enabled": true, "metadata": [:] as [String: Any], "source_range": NSNull()],
        ]
        let data = try JSONSerialization.data(withJSONObject: timeline, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: path))
    }
}
