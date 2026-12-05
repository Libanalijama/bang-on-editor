import AVFoundation
import Foundation

/// A sound file the editor brought in (music or a sound effect), listed so Ask can place it.
public struct SoundFile: Codable, Equatable, Identifiable {
    public var id: String { path }
    public var path: String
    public var duration: Double
    public var name: String { (path as NSString).lastPathComponent }
    public init(path: String, duration: Double) { self.path = path; self.duration = duration }
}

/// Music or a sound effect laid on the edit, pinned to a moment of the footage like B-roll.
public struct SoundClip: Codable, Equatable, Identifiable {
    public enum Kind: String, Codable { case music, sfx }
    public var id: String
    public var kind: Kind
    public var path: String
    public var srcIn: Double
    public var duration: Double
    public var anchorAsset: String
    public var anchorSource: Double
    /// Level when nobody is talking (dB; 0 = as the file is).
    public var gainDb: Double
    /// How far it dips under speech (dB; music 0 means no ducking).
    public var duckDb: Double
    public var fadeIn: Double
    public var fadeOut: Double

    public init(id: String = "s" + UUID().uuidString.prefix(8).lowercased(), kind: Kind, path: String, srcIn: Double = 0,
                duration: Double, anchorAsset: String, anchorSource: Double) {
        self.id = id; self.kind = kind; self.path = path; self.srcIn = srcIn; self.duration = duration
        self.anchorAsset = anchorAsset; self.anchorSource = anchorSource
        gainDb = kind == .music ? -6 : -3
        duckDb = kind == .music ? 14 : 0
        fadeIn = kind == .music ? 1.0 : 0
        fadeOut = kind == .music ? 2.0 : 0.05
    }
    public var name: String { (path as NSString).lastPathComponent }
}

/// Mix settings for the finished film.
public struct MixSettings: Codable, Equatable {
    /// Integrated loudness the export is brought to (LUFS). -14 suits YouTube/Spotify-style platforms.
    public var loudness: Double? = -14
    public var truePeak = -1.0
    public init() {}
}

extension Project {
    /// Where a spoken word ends on the timeline. Whisper's word ends often run past the cut that closes the shot,
    /// so then it ends where its shot ends (or shortly after its start).
    public func wordEnd(asset: String, start: Double, end: Double) -> Double? {
        if let e = timelineTime(asset: asset, source: max(start, end - 0.01)) { return e }
        guard let a = timelineTime(asset: asset, source: start), let loc = locate(a) else { return nil }
        let shotEnd = a + (clips[loc.index].srcOut - loc.source)
        return min(shotEnd, a + max(0.05, end - start))
    }

    public var placedSounds: [(sound: SoundClip, start: Double)] {
        sounds.compactMap { s in timelineTime(asset: s.anchorAsset, source: s.anchorSource).map { (s, $0) } }
            .filter { $0.start < duration }
    }
}

public enum Sound {
    /// When someone is talking on the timeline, from the transcript's words, short gaps closed.
    public static func speech(_ p: Project, _ an: [String: MediaAnalysis], gap: Double = 0.45) -> [ClosedRange<Double>] {
        var spans: [ClosedRange<Double>] = []
        for e in StoryWords(p, an).entries {
            guard let a = p.timelineTime(asset: e.assetId, source: e.word.start) else { continue }
            let b = p.wordEnd(asset: e.assetId, start: e.word.start, end: e.word.end) ?? a + 0.2
            spans.append(a...max(a + 0.05, b))
        }
        spans.sort { $0.lowerBound < $1.lowerBound }
        var out: [ClosedRange<Double>] = []
        for s in spans {
            if let l = out.last, s.lowerBound - l.upperBound <= gap { out[out.count - 1] = l.lowerBound...max(l.upperBound, s.upperBound) }
            else { out.append(s) }
        }
        return out
    }

    static func linear(_ db: Double) -> Float { Float(pow(10, db / 20)) }

    /// Volume automation for one placed sound: fades, and dips under speech for music.
    static func automate(_ prm: AVMutableAudioMixInputParameters, _ s: SoundClip, start: Double, length: Double, speech: [ClosedRange<Double>]) {
        func ct(_ t: Double) -> CMTime { CMTime(seconds: t, preferredTimescale: 60000) }
        let end = start + length
        let up = linear(s.gainDb), down = linear(s.gainDb - s.duckDb)
        // Level at each moment, as (time, gain) points; the mix ramps linearly between them.
        var pts: [(Double, Float)] = []
        let attack = 0.15, release = 0.5
        if s.duckDb > 0 {
            var t = start
            pts.append((start, up))
            for sp in speech where sp.upperBound > start && sp.lowerBound < end {
                let a = max(start, sp.lowerBound - attack), b = min(end, sp.upperBound)
                if a > t { pts.append((a, up)) }
                pts.append((min(end, a + attack), down))
                pts.append((b, down))
                t = min(end, b + release)
                pts.append((t, up))
            }
            pts.append((end, up))
        } else {
            pts = [(start, up), (end, up)]
        }
        // Fades scale whatever level is there.
        func fade(_ t: Double) -> Float {
            var f: Float = 1
            if s.fadeIn > 0, t < start + s.fadeIn { f = min(f, Float((t - start) / s.fadeIn)) }
            if s.fadeOut > 0, t > end - s.fadeOut { f = min(f, Float((end - t) / s.fadeOut)) }
            return max(0, f)
        }
        var times = Set(pts.map { $0.0 })
        if s.fadeIn > 0 { times.insert(min(end, start + s.fadeIn)) }
        if s.fadeOut > 0 { times.insert(max(start, end - s.fadeOut)) }
        func level(_ t: Double) -> Float {
            // Interpolate the duck curve at t.
            let sorted = pts.sorted { $0.0 < $1.0 }
            guard let i = sorted.firstIndex(where: { $0.0 >= t }) else { return sorted.last?.1 ?? up }
            if i == 0 || sorted[i].0 == t { return sorted[i].1 }
            let (t0, v0) = sorted[i - 1], (t1, v1) = sorted[i]
            return v0 + (v1 - v0) * Float((t - t0) / max(1e-6, t1 - t0))
        }
        let ts = times.filter { $0 >= start && $0 <= end }.sorted()
        for (a, b) in zip(ts, ts.dropFirst()) where b - a > 1e-4 {
            prm.setVolumeRamp(fromStartVolume: level(a) * fade(a), toEndVolume: level(b) * fade(b),
                              timeRange: CMTimeRange(start: ct(a), end: ct(b)))
        }
        prm.setVolume(0, at: ct(end))
    }

    // MARK: Loudness

    /// Brings a finished movie to the target loudness (two-pass EBU R128), keeping the picture as it is.
    public static func normalize(_ path: String, lufs: Double, truePeak: Double) throws -> String {
        let ffmpeg = try Tools.require("ffmpeg")
        let filter = String(format: "loudnorm=I=%.1f:TP=%.1f:LRA=11", lufs, truePeak)
        let first = try run(ffmpeg, ["-hide_banner", "-nostats", "-i", path, "-af", filter + ":print_format=json", "-vn", "-f", "null", "-"], timeout: 1800)
        guard let s = first.stderr.range(of: "{", options: .backwards), let e = first.stderr.range(of: "}", options: .backwards),
              let m = try? JSONSerialization.jsonObject(with: Data(first.stderr[s.lowerBound...e.lowerBound].utf8)) as? [String: String],
              let ii = m["input_i"], let tp = m["input_tp"], let lra = m["input_lra"], let th = m["input_thresh"], let off = m["target_offset"] else {
            throw EngineError.other("Couldn't measure the loudness")
        }
        let second = filter + ":measured_I=\(ii):measured_TP=\(tp):measured_LRA=\(lra):measured_thresh=\(th):offset=\(off):linear=true"
        let ext = (path as NSString).pathExtension.lowercased()
        let tmp = (path as NSString).deletingPathExtension + ".loud." + ext
        let codec: [String] = (try? run(Tools.require("ffprobe"), ["-v", "error", "-select_streams", "a:0", "-show_entries", "stream=codec_name", "-of", "csv=p=0", path]))?
            .stdout.contains("pcm") == true ? ["-c:a", "pcm_s24le"] : ["-c:a", "aac", "-b:a", "320k"]
        let r = try run(ffmpeg, ["-v", "error", "-y", "-i", path, "-map", "0", "-c:v", "copy", "-af", second, "-ar", "48000"] + codec + [tmp], timeout: 3600)
        guard r.status == 0, FileManager.default.fileExists(atPath: tmp) else { throw EngineError.toolFailed("ffmpeg loudnorm", r.status, r.stderr) }
        _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: path), withItemAt: URL(fileURLWithPath: tmp))
        return String(format: "Loudness %@ → %.0f LUFS", ii, lufs)
    }

    public static func probeDuration(_ path: String) -> Double? {
        guard let p = Tools.find("ffprobe"),
              let r = try? run(p, ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path]) else { return nil }
        return Double(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

// MARK: - Captions as a file

public enum Captions {
    public struct Cue { public var start: Double; public var end: Double; public var text: String }

    /// Caption cues from the words in the edit: at most ~32 characters and 2 lines' worth, broken at pauses
    /// and sentence ends, each on screen at least 0.8 s.
    public static func cues(_ p: Project, _ an: [String: MediaAnalysis], maxChars: Int = 32) -> [Cue] {
        var cues: [Cue] = [], words: [(Double, Double, String)] = []
        for e in StoryWords(p, an).entries {
            guard let a = p.timelineTime(asset: e.assetId, source: e.word.start) else { continue }
            let b = p.wordEnd(asset: e.assetId, start: e.word.start, end: e.word.end) ?? a + 0.3
            words.append((a, b, e.word.text.trimmingCharacters(in: .whitespaces)))
        }
        words.sort { $0.0 < $1.0 }
        var cur: [(Double, Double, String)] = []
        func flush() {
            guard let f = cur.first, let l = cur.last else { return }
            cues.append(Cue(start: f.0, end: max(l.1, f.0 + 0.8), text: cur.map(\.2).joined(separator: " ")))
            cur = []
        }
        for w in words {
            if let l = cur.last {
                let len = (cur.map(\.2).joined(separator: " ") + " " + w.2).count
                if w.0 - l.1 > 0.6 || len > maxChars || w.0 - cur[0].0 > 3.5 || ".?!".contains(l.2.last ?? " ") { flush() }
            }
            cur.append(w)
        }
        flush()
        for i in cues.indices.dropLast() where cues[i].end > cues[i + 1].start { cues[i].end = cues[i + 1].start }
        return cues
    }

    public static func srt(_ cues: [Cue]) -> String {
        func t(_ s: Double) -> String {
            let ms = Int((s * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
        }
        return cues.enumerated().map { "\($0.offset + 1)\n\(t($0.element.start)) --> \(t($0.element.end))\n\($0.element.text)\n" }.joined(separator: "\n")
    }
}
