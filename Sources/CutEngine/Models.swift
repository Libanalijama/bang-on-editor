import Foundation

/// A piece of source media (one camera file, recorder file, etc.).
public struct MediaAsset: Codable, Identifiable, Equatable {
    public var id: String
    public var path: String
    public var duration: Double
    /// Frame rate as a ratio, e.g. 60000/1001 for 59.94.
    public var fpsNum: Int
    public var fpsDen: Int
    public var width: Int
    public var height: Int
    public var hasAudio: Bool
    /// Source timecode of the first frame, as a frame count at the nominal rate (nil if the file has none).
    public var startTimecodeFrames: Int?
    public var startTimecode: String?

    public var fps: Double { Double(fpsNum) / Double(fpsDen) }
    public var frameDuration: Double { Double(fpsDen) / Double(fpsNum) }
    public var fileName: String { URL(fileURLWithPath: path).lastPathComponent }
    /// A sound recorder's file (no picture).
    public var isAudioOnly: Bool { width == 0 || height == 0 }
}

public struct Word: Codable, Equatable {
    public var text: String
    public var start: Double
    public var end: Double
}

public struct TimeSpan: Codable, Equatable, Hashable {
    public var start: Double
    public var end: Double
    public init(_ start: Double, _ end: Double) { self.start = start; self.end = end }
    public var duration: Double { end - start }
    public func contains(_ t: Double) -> Bool { t >= start && t < end }
    public func overlaps(_ o: TimeSpan) -> Bool { start < o.end && o.start < end }
}

/// Everything learnt about one asset's audio and speech. Cached next to the project.
public struct MediaAnalysis: Codable {
    public var assetId: String
    /// Loudness in dBFS, one value per `hop` seconds.
    public var envelope: [Float]
    public var hop: Double
    public var noiseFloorDb: Float
    public var speechLevelDb: Float
    public var thresholdDb: Float
    /// Spans the audio says are speech (or any sound above the threshold).
    public var speech: [TimeSpan]
    public var words: [Word]
    /// False when only the sound was measured (an extra multicam angle); nil in older files means true.
    public var transcribed: Bool?
}

public enum CutReason: String, Codable, CaseIterable {
    case silence        // dead air between phrases
    case lead           // before the first kept word / after the last
    case falseStart     // an abandoned attempt at a line
    case repeatedTake   // an earlier take of a line said again later
    case offScript      // chatter, slate talk, talking to crew
    case filler         // um / uh
    case manual         // the editor removed it
    case otherTake      // this line is used from a different take (another clip)

    public var label: String {
        switch self {
        case .silence: return "Gap"
        case .lead: return "Before / after the take"
        case .falseStart: return "False start"
        case .repeatedTake: return "Earlier take"
        case .offScript: return "Off-script"
        case .filler: return "Filler"
        case .manual: return "Removed by you"
        case .otherTake: return "Other take used"
        }
    }
}

/// A span of source the edit leaves out, and why. Shown to the editor so any of it can be restored.
public struct RemovedRange: Codable, Identifiable, Equatable {
    public var id: String
    public var assetId: String
    public var span: TimeSpan
    public var reason: CutReason
    public var note: String
    public var restored: Bool = false

    public init(id: String, assetId: String, span: TimeSpan, reason: CutReason, note: String) {
        self.id = id; self.assetId = assetId; self.span = span; self.reason = reason; self.note = note
    }
}

/// One clip on the main storyline: a range of a source file. Video and audio stay linked.
public struct Clip: Codable, Identifiable, Equatable {
    public var id: String
    public var assetId: String
    public var srcIn: Double
    public var srcOut: Double
    /// Multicam: the picture comes from this angle (another clip), starting at `videoIn` in its own time.
    /// The sound always comes from `assetId`.
    public var video: String?
    public var videoIn: Double?
    public var duration: Double { srcOut - srcIn }
    public var videoAsset: String { video ?? assetId }
    public var videoStart: Double { videoIn ?? srcIn }

    public init(id: String = UUID().uuidString, assetId: String, srcIn: Double, srcOut: Double) {
        self.id = id; self.assetId = assetId; self.srcIn = srcIn; self.srcOut = srcOut
    }
}

/// One camera of a multicam group. Its time = the sound angle's time − `offset`.
public struct Angle: Codable, Equatable {
    public var assetId: String
    public var offset: Double
    /// How well its sound matched the sound angle (0…1).
    public var score: Double
    public init(assetId: String, offset: Double, score: Double) { self.assetId = assetId; self.offset = offset; self.score = score }
}

/// From `at` (sound angle's source time) on, use this angle.
public struct AngleCut: Codable, Equatable {
    public var at: Double
    public var angle: String
    public init(at: Double, angle: String) { self.at = at; self.angle = angle }
}

/// The editor's own choice of angle for a stretch (sound angle's source time).
public struct AngleOverride: Codable, Equatable {
    public var span: TimeSpan
    public var angle: String
    public init(span: TimeSpan, angle: String) { self.span = span; self.angle = angle }
}

/// A shot laid over the main story on track V2 (B-roll). It is pinned to a moment of the main footage
/// (`anchorAsset` at `anchorSource`), so it moves with the edit when cuts or pacing change.
public struct Overlay: Codable, Equatable, Identifiable {
    public var id: String
    public var assetId: String
    public var srcIn: Double
    public var srcOut: Double
    public var anchorAsset: String
    public var anchorSource: Double
    /// Sound of the B-roll itself (0 = muted, the usual).
    public var volume: Float = 0
    /// A look on this shot only: "bw", "flicker" (old black-and-white film), "sepia" (nil = as shot).
    public var effect: String?
    /// Effect Controls: position, scale, rotation, opacity, keyframes (times in this clip's source seconds).
    public var motion: EffectControls?
    /// Video track: 2 = V2 (the default), 3 = V3 … Higher tracks are drawn on top.
    public var track: Int?
    public var duration: Double { srcOut - srcIn }
    public var videoTrack: Int { max(2, track ?? 2) }
    public init(id: String = UUID().uuidString, assetId: String, srcIn: Double, srcOut: Double, anchorAsset: String, anchorSource: Double) {
        self.id = id; self.assetId = assetId; self.srcIn = srcIn; self.srcOut = srcOut
        self.anchorAsset = anchorAsset; self.anchorSource = anchorSource
    }
}

/// A quick move at a moment of the edit — a whip pan, a glitch or a flash — pinned to the footage
/// (`assetId` at `source`) so it moves with the edit. It plays `duration` seconds centred on that moment.
public struct Transition: Codable, Equatable, Identifiable {
    public static let kinds = ["whip", "glitch", "flash", "dip"]
    public var id: String
    public var kind: String
    public var assetId: String
    public var source: Double
    public var duration: Double
    public init(id: String = UUID().uuidString, kind: String, assetId: String, source: Double, duration: Double = 0.3) {
        self.id = id; self.kind = kind; self.assetId = assetId; self.source = source; self.duration = duration
    }
}

/// How one cut plays. The cut is found by the clip that starts there (`assetId`, its source time `at`).
public struct CutStyle: Codable, Equatable {
    public var assetId: String
    public var at: Double
    /// Cross-dissolve length in seconds (0 = straight cut). Uses footage just outside the cut.
    public var dissolve: Double = 0
    /// Sound leads the picture by this many seconds (a J-cut); negative = sound trails (an L-cut).
    public var audioLead: Double = 0
    public init(assetId: String, at: Double, dissolve: Double = 0, audioLead: Double = 0) {
        self.assetId = assetId; self.at = at; self.dissolve = dissolve; self.audioLead = audioLead
    }
}

/// A note pinned to a moment of the footage.
public struct Marker: Codable, Equatable, Identifiable {
    public var id: String
    public var assetId: String
    public var source: Double
    public var note: String
    public init(id: String = UUID().uuidString, assetId: String, source: Double, note: String) {
        self.id = id; self.assetId = assetId; self.source = source; self.note = note
    }
}

/// Cameras that filmed the same moment, synced by their sound.
public struct MulticamGroup: Codable, Equatable, Identifiable {
    public var id: String
    /// The angle whose sound and transcript the edit uses.
    public var audio: String
    public var angles: [Angle]
    /// Automatic angle choice (cut to whoever is speaking).
    public var auto: [AngleCut] = []
    public var overrides: [AngleOverride] = []
    /// People usually in frame per angle (from face detection).
    public var people: [String: Int] = [:]
    public init(id: String, audio: String, angles: [Angle]) { self.id = id; self.audio = audio; self.angles = angles }
    public func angle(_ id: String) -> Angle? { angles.first { $0.assetId == id } }
    public func number(_ id: String) -> Int? { angles.firstIndex { $0.assetId == id }.map { $0 + 1 } }
}

/// How much air the cut leaves: the pause length that gets cut down, and the room kept either side.
public struct Feel: Codable, Equatable {
    public var maxPause: Double
    public var tail: Double
    public var lead: Double
    public init(maxPause: Double, tail: Double, lead: Double) { self.maxPause = maxPause; self.tail = tail; self.lead = lead }
}

public enum Pacing: String, Codable, CaseIterable {
    case natural, tight, punchy

    public var feel: Feel { Feel(maxPause: maxPause, tail: tail, lead: lead) }

    public var label: String {
        switch self {
        case .natural: return "Natural"
        case .tight: return "Tight"
        case .punchy: return "Punchy"
        }
    }

    /// Pauses longer than this get cut down.
    public var maxPause: Double {
        switch self { case .natural: return 0.70; case .tight: return 0.42; case .punchy: return 0.28 }
    }
    /// Room kept after the last sound of a phrase.
    public var tail: Double {
        switch self { case .natural: return 0.20; case .tight: return 0.13; case .punchy: return 0.09 }
    }
    /// Room kept before the first sound of the next phrase.
    public var lead: Double {
        switch self { case .natural: return 0.16; case .tight: return 0.10; case .punchy: return 0.07 }
    }
}

/// One delivery of a line, in one clip: a run of that clip's words.
public struct TakeRef: Codable, Equatable, Hashable {
    public var assetId: String
    public var from: Int
    public var to: Int
    public init(assetId: String, from: Int, to: Int) { self.assetId = assetId; self.from = from; self.to = to }
}

/// The same line said in several takes (across clips). One take is used; the others are left out.
public struct TakeGroup: Codable, Equatable, Identifiable {
    public var id: String
    public var text: String          // the line, as said in the chosen take
    public var takes: [TakeRef]      // in story order
    public var chosen: Int           // index into takes
    public var reason: String        // why that take was chosen
    public var pinned = false        // the editor picked it; re-matching keeps the choice
    public init(id: String = UUID().uuidString, text: String, takes: [TakeRef], chosen: Int, reason: String) {
        self.id = id; self.text = text; self.takes = takes; self.chosen = chosen; self.reason = reason
    }
}

public struct Project: Codable {
    public var version: Int = 2
    public var name: String
    public var media: [MediaAsset]
    public var clips: [Clip]
    public var removed: [RemovedRange]
    public var pacing: Pacing
    public var notes: [String] = []
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()

    // The editor's own decisions, layered on top of the automatic cut so they survive re-planning
    // (for example a pacing change).
    /// Source ranges the editor took out (each carries its clip's id).
    public var manualRemovals: [RemovedRange] = []
    /// Source ranges the editor brought back, per clip.
    public var restored: [String: [TimeSpan]] = [:]
    /// Source times where the editor split a clip, per clip.
    public var splits: [String: [Double]] = [:]
    /// The AI/rules flub findings per asset, kept so re-planning needs no new AI call.
    public var findings: [String: [FlubDetector.Finding]] = [:]
    public var aiProvider: String?
    public var aiError: String?
    /// Story order of the clips (asset ids). Clips not listed follow in import order.
    public var order: [String] = []
    /// Lines said in more than one clip, and which take is used.
    public var takeGroups: [TakeGroup] = []
    /// Clips the editor left out of the edit entirely.
    public var excluded: Set<String> = []
    /// Multicam groups: angles other than each group's sound angle don't appear in the story by themselves.
    public var multicam: [MulticamGroup] = []
    /// B-roll laid over the story (track V2), clips imported as B-roll, cut styles and markers.
    public var overlays: [Overlay] = []
    public var broll: Set<String> = []
    public var cutStyles: [CutStyle] = []
    public var markers: [Marker] = []
    public var transitions: [Transition] = []
    /// Clips the editor dragged to a new place on V1 (applied in order after every rebuild of the cut).
    public var clipMoves: [ClipMove] = []
    /// Effects on story clips (V1), pinned to a moment inside the clip so they survive re-cuts.
    public var clipFX: [ClipFX] = []
    /// Effect Controls on story clips (position, scale, rotation, opacity, keyframes).
    public var clipMotion: [ClipMotion] = []
    /// What each B-roll clip shows (one line, from its frames), so the AI can place it by meaning.
    public var brollNotes: [String: String] = [:]
    /// Graphics over the edit (titles, lower thirds, …) and the house look they start from.
    public var graphics: [Graphic] = []
    public var brand = Brand()
    /// Sound files brought in, the music and effects laid on the edit, and the final mix settings.
    public var soundFiles: [SoundFile] = []
    public var sounds: [SoundClip] = []
    public var mix = MixSettings()
    /// Stage 8: a reference video's measured style, pauses matched to it, and punch-in zooms.
    public var reference: ReferenceStyle?
    public var feelOverride: Feel?
    public var punches: [Punch] = []
    /// Stage 9: the edit plays from light proxies of big footage (export always uses the originals).
    public var proxies: [String: String] = [:]
    /// Stage 10: plain subtitles drawn by the editor (nil = none), and the colour grade.
    public var subtitles: Subtitles?
    public var grade = ColorGrade()
    /// Spelling corrections to the transcript ("raphae" → "Raphael"), whole words, any case: subtitles and .srt.
    public var wordFixes: [String: String] = [:]

    public init(name: String, media: [MediaAsset], clips: [Clip], removed: [RemovedRange], pacing: Pacing) {
        self.name = name; self.media = media; self.clips = clips; self.removed = removed; self.pacing = pacing
    }

    enum CodingKeys: String, CodingKey {
        case version, name, media, clips, removed, pacing, notes, createdAt, updatedAt
        case clipMoves, clipFX, clipMotion, brollNotes, manualRemovals, restored, splits, findings, aiProvider, aiError, order, takeGroups, excluded, multicam, overlays, broll, cutStyles, markers, transitions, graphics, brand, soundFiles, sounds, mix, reference, feelOverride, punches, proxies, subtitles, grade, wordFixes
        // Stage 1–2 files (one clip): read and converted, never written.
        case restoredSpans, splitPoints
    }

    /// Reads any project file this app has written, old ones included; missing fields get defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        media = try c.decode([MediaAsset].self, forKey: .media)
        clips = try c.decodeIfPresent([Clip].self, forKey: .clips) ?? []
        removed = try c.decodeIfPresent([RemovedRange].self, forKey: .removed) ?? []
        pacing = try c.decodeIfPresent(Pacing.self, forKey: .pacing) ?? .tight
        notes = try c.decodeIfPresent([String].self, forKey: .notes) ?? []
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        manualRemovals = try c.decodeIfPresent([RemovedRange].self, forKey: .manualRemovals) ?? []
        restored = try c.decodeIfPresent([String: [TimeSpan]].self, forKey: .restored) ?? [:]
        splits = try c.decodeIfPresent([String: [Double]].self, forKey: .splits) ?? [:]
        findings = try c.decodeIfPresent([String: [FlubDetector.Finding]].self, forKey: .findings) ?? [:]
        aiProvider = try c.decodeIfPresent(String.self, forKey: .aiProvider)
        aiError = try c.decodeIfPresent(String.self, forKey: .aiError)
        order = try c.decodeIfPresent([String].self, forKey: .order) ?? []
        takeGroups = try c.decodeIfPresent([TakeGroup].self, forKey: .takeGroups) ?? []
        excluded = try c.decodeIfPresent(Set<String>.self, forKey: .excluded) ?? []
        multicam = try c.decodeIfPresent([MulticamGroup].self, forKey: .multicam) ?? []
        overlays = try c.decodeIfPresent([Overlay].self, forKey: .overlays) ?? []
        broll = try c.decodeIfPresent(Set<String>.self, forKey: .broll) ?? []
        cutStyles = try c.decodeIfPresent([CutStyle].self, forKey: .cutStyles) ?? []
        markers = try c.decodeIfPresent([Marker].self, forKey: .markers) ?? []
        transitions = try c.decodeIfPresent([Transition].self, forKey: .transitions) ?? []
        clipMoves = try c.decodeIfPresent([ClipMove].self, forKey: .clipMoves) ?? []
        clipFX = try c.decodeIfPresent([ClipFX].self, forKey: .clipFX) ?? []
        clipMotion = try c.decodeIfPresent([ClipMotion].self, forKey: .clipMotion) ?? []
        brollNotes = try c.decodeIfPresent([String: String].self, forKey: .brollNotes) ?? [:]
        // Graphics from the first (template) design are dropped rather than failing the whole project.
        graphics = (try? c.decodeIfPresent([Graphic].self, forKey: .graphics)) ?? []
        brand = (try? c.decodeIfPresent(Brand.self, forKey: .brand)) ?? Brand()
        soundFiles = try c.decodeIfPresent([SoundFile].self, forKey: .soundFiles) ?? []
        sounds = try c.decodeIfPresent([SoundClip].self, forKey: .sounds) ?? []
        mix = try c.decodeIfPresent(MixSettings.self, forKey: .mix) ?? MixSettings()
        reference = try? c.decodeIfPresent(ReferenceStyle.self, forKey: .reference)
        feelOverride = try c.decodeIfPresent(Feel.self, forKey: .feelOverride)
        punches = try c.decodeIfPresent([Punch].self, forKey: .punches) ?? []
        proxies = try c.decodeIfPresent([String: String].self, forKey: .proxies) ?? [:]
        subtitles = try c.decodeIfPresent(Subtitles.self, forKey: .subtitles)
        grade = try c.decodeIfPresent(ColorGrade.self, forKey: .grade) ?? ColorGrade()
        wordFixes = try c.decodeIfPresent([String: String].self, forKey: .wordFixes) ?? [:]
        if let first = media.first?.id {
            if let old = try c.decodeIfPresent([TimeSpan].self, forKey: .restoredSpans), !old.isEmpty { restored[first, default: []] += old }
            if let old = try c.decodeIfPresent([Double].self, forKey: .splitPoints), !old.isEmpty { splits[first, default: []] += old }
        }
        version = 2
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version); try c.encode(name, forKey: .name); try c.encode(media, forKey: .media)
        try c.encode(clips, forKey: .clips); try c.encode(removed, forKey: .removed); try c.encode(pacing, forKey: .pacing)
        try c.encode(notes, forKey: .notes); try c.encode(createdAt, forKey: .createdAt); try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(manualRemovals, forKey: .manualRemovals); try c.encode(restored, forKey: .restored)
        try c.encode(splits, forKey: .splits); try c.encode(findings, forKey: .findings)
        try c.encodeIfPresent(aiProvider, forKey: .aiProvider); try c.encodeIfPresent(aiError, forKey: .aiError)
        try c.encode(order, forKey: .order); try c.encode(takeGroups, forKey: .takeGroups); try c.encode(excluded, forKey: .excluded)
        try c.encode(multicam, forKey: .multicam)
        try c.encode(overlays, forKey: .overlays); try c.encode(broll, forKey: .broll)
        try c.encode(cutStyles, forKey: .cutStyles); try c.encode(markers, forKey: .markers); try c.encode(transitions, forKey: .transitions)
        try c.encode(clipMoves, forKey: .clipMoves); try c.encode(clipFX, forKey: .clipFX); try c.encode(clipMotion, forKey: .clipMotion); try c.encode(brollNotes, forKey: .brollNotes)
        try c.encode(graphics, forKey: .graphics); try c.encode(brand, forKey: .brand)
        try c.encode(soundFiles, forKey: .soundFiles); try c.encode(sounds, forKey: .sounds); try c.encode(mix, forKey: .mix)
        try c.encodeIfPresent(reference, forKey: .reference); try c.encodeIfPresent(feelOverride, forKey: .feelOverride)
        try c.encode(punches, forKey: .punches); try c.encode(proxies, forKey: .proxies)
        try c.encodeIfPresent(subtitles, forKey: .subtitles); try c.encode(grade, forKey: .grade); try c.encode(wordFixes, forKey: .wordFixes)
    }

    /// Clips in story order (excluded ones and the extra angles of multicam groups left out).
    public var storyOrder: [MediaAsset] {
        let listed = order.compactMap { id in media.first { $0.id == id } }
        let rest = media.filter { m in !order.contains(m.id) }
        let angles = Set(multicam.flatMap { g in g.angles.map(\.assetId).filter { $0 != g.audio } })
        // A sound recorder's file has no picture of its own: it's in the story only as a multicam's sound.
        let sounds = Set(multicam.map(\.audio))
        return (listed + rest).filter { !excluded.contains($0.id) && !angles.contains($0.id) && !broll.contains($0.id)
            && (!$0.isAudioOnly || sounds.contains($0.id)) }
    }

    /// Timeline time of a moment of the footage, if that moment is in the edit.
    public func timelineTime(asset: String, source s: Double) -> Double? {
        var t = 0.0
        for c in clips {
            if c.assetId == asset && s >= c.srcIn - 1e-6 && s < c.srcOut { return t + max(0, s - c.srcIn) }
            t += c.duration
        }
        return nil
    }

    /// Where each B-roll shot sits on the timeline now (shots whose moment was cut out are left off).
    public var placedOverlays: [(overlay: Overlay, start: Double)] {
        overlays.compactMap { o in timelineTime(asset: o.anchorAsset, source: o.anchorSource).map { (o, $0) } }
            .filter { $0.start < duration }
    }

    /// Where each transition plays on the timeline now (its centre), left off when its moment is cut out.
    public var placedTransitions: [(transition: Transition, at: Double)] {
        transitions.compactMap { x in timelineTime(asset: x.assetId, source: x.source).map { (x, $0) } }
    }

    /// The style of the cut where clip `i` starts (straight cut if none was set). Matched within 0.3 s of
    /// source time, so a pacing change that nudges the cut doesn't lose it.
    public func style(at i: Int) -> CutStyle? {
        guard i > 0, i < clips.count else { return nil }
        let c = clips[i]
        return cutStyles.last { $0.assetId == c.assetId && abs($0.at - c.srcIn) < 0.3 }
    }

    public func group(of assetId: String) -> MulticamGroup? {
        multicam.first { g in g.angles.contains { $0.assetId == assetId } }
    }

    public func asset(_ id: String) -> MediaAsset? { media.first { $0.id == id } }
    public var duration: Double { clips.reduce(0) { $0 + $1.duration } }

    /// Timeline start of each clip.
    public var clipStarts: [Double] {
        var t = 0.0
        return clips.map { c in defer { t += c.duration }; return t }
    }

    /// Where a timeline time lands: clip index and the source time inside it.
    public func locate(_ t: Double) -> (index: Int, source: Double)? {
        var start = 0.0
        for (i, c) in clips.enumerated() {
            if t < start + c.duration || i == clips.count - 1 {
                return (i, min(c.srcOut, c.srcIn + max(0, t - start)))
            }
            start += c.duration
        }
        return nil
    }

    /// Timeline time for a source time, if that moment is in the edit.
    public func timelineTime(assetId: String, source: Double) -> Double? {
        var start = 0.0
        for c in clips {
            if c.assetId == assetId && source >= c.srcIn && source < c.srcOut { return start + (source - c.srcIn) }
            start += c.duration
        }
        return nil
    }
}

public extension Double {
    /// Snap to the nearest frame boundary.
    func snapped(toFrame fd: Double) -> Double { (self / fd).rounded() * fd }
}

public func formatTime(_ t: Double, fps: Double = 0) -> String {
    let neg = t < 0
    let a = abs(t)
    let h = Int(a) / 3600
    let m = (Int(a) % 3600) / 60
    let s = Int(a) % 60
    if fps > 0 {
        // Timecode: HH:MM:SS:FF
        let f = min(Int(fps.rounded()) - 1, Int(((a - floor(a)) * fps + 1e-6).rounded(.down)))
        return String(format: "%@%02d:%02d:%02d:%02d", neg ? "-" : "", h, m, s, f)
    }
    let cs = Int(((a - floor(a)) * 100).rounded(.down))
    if h > 0 { return String(format: "%@%d:%02d:%02d.%02d", neg ? "-" : "", h, m, s, cs) }
    return String(format: "%@%d:%02d.%02d", neg ? "-" : "", m, s, cs)
}


/// A story clip moved on V1: the clip holding `source` of `asset` goes before the clip holding `beforeSource` of
/// `beforeAsset` (or to the end when that is nil). Pinned to source moments, so trims and re-cuts keep it.
public struct ClipMove: Codable, Equatable {
    public var asset: String; public var source: Double
    public var beforeAsset: String?; public var beforeSource: Double?
    public init(asset: String, source: Double, beforeAsset: String?, beforeSource: Double?) {
        self.asset = asset; self.source = source; self.beforeAsset = beforeAsset; self.beforeSource = beforeSource
    }
}

/// An effect on the story clip that holds `source` of `asset`.
public struct ClipFX: Codable, Equatable {
    public var asset: String; public var source: Double; public var effect: String
    public init(asset: String, source: Double, effect: String) { self.asset = asset; self.source = source; self.effect = effect }
}

extension Project {
    static func index(_ clips: [Clip], _ asset: String, _ s: Double) -> Int? {
        clips.firstIndex { $0.assetId == asset && s >= $0.srcIn - 1e-6 && s < $0.srcOut }
    }

    /// The clips with the editor's moves applied.
    public static func applyMoves(_ clips0: [Clip], _ moves: [ClipMove]) -> [Clip] {
        var clips = clips0
        for m in moves {
            guard let i = index(clips, m.asset, m.source) else { continue }
            let c = clips.remove(at: i)
            if let ba = m.beforeAsset, let bs = m.beforeSource, let j = index(clips, ba, bs) { clips.insert(c, at: j) }
            else if m.beforeAsset == nil { clips.append(c) }
            else { clips.insert(c, at: min(i, clips.count)) }
        }
        return clips
    }

    /// The effect on story clip c (nil = as shot).
    public func effect(of c: Clip) -> String? {
        clipFX.last { $0.asset == c.assetId && $0.source >= c.srcIn - 1e-6 && $0.source < c.srcOut }?.effect
    }
}
