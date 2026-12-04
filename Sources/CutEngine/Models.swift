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
}

public enum CutReason: String, Codable, CaseIterable {
    case silence        // dead air between phrases
    case lead           // before the first kept word / after the last
    case falseStart     // an abandoned attempt at a line
    case repeatedTake   // an earlier take of a line said again later
    case offScript      // chatter, slate talk, talking to crew
    case filler         // um / uh
    case manual         // the editor removed it

    public var label: String {
        switch self {
        case .silence: return "Gap"
        case .lead: return "Before / after the take"
        case .falseStart: return "False start"
        case .repeatedTake: return "Earlier take"
        case .offScript: return "Off-script"
        case .filler: return "Filler"
        case .manual: return "Removed by you"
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
    public var duration: Double { srcOut - srcIn }

    public init(id: String = UUID().uuidString, assetId: String, srcIn: Double, srcOut: Double) {
        self.id = id; self.assetId = assetId; self.srcIn = srcIn; self.srcOut = srcOut
    }
}

public enum Pacing: String, Codable, CaseIterable {
    case natural, tight, punchy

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

public struct Project: Codable {
    public var version: Int = 1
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
    /// Source ranges the editor took out.
    public var manualRemovals: [RemovedRange] = []
    /// Source ranges the editor brought back.
    public var restoredSpans: [TimeSpan] = []
    /// Source times where the editor split a clip.
    public var splitPoints: [Double] = []
    /// The AI/rules flub findings per asset, kept so re-planning needs no new AI call.
    public var findings: [String: [FlubDetector.Finding]] = [:]
    public var aiProvider: String?
    public var aiError: String?

    public init(name: String, media: [MediaAsset], clips: [Clip], removed: [RemovedRange], pacing: Pacing) {
        self.name = name; self.media = media; self.clips = clips; self.removed = removed; self.pacing = pacing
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
