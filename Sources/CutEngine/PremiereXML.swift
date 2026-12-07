import Foundation

/// Writes the edit as Final Cut Pro 7 XML (xmeml v4), the format Premiere Pro (File → Import) and
/// DaVinci Resolve both read. V1 is the cut (Effect Controls or zooms as Basic Motion keyframes), V2+ B-roll on its tracks, then graphics
/// (their transparent renders), A1 the dialogue, A2+ music and effects. Plain subtitles go beside it as .srt.
public enum PremiereXML {
    public static func write(_ p: Project, to path: String) throws {
        try xml(p).write(toFile: path, atomically: true, encoding: .utf8)
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func pathURL(_ path: String) -> String {
        "file://localhost" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)
    }

    public static func xml(_ p: Project) -> String {
        let first = p.pictureAsset
        let fpsNum = first?.fpsNum ?? 30, fpsDen = first?.fpsDen ?? 1
        let fps = Double(fpsNum) / Double(fpsDen)
        let timebase = Int(fps.rounded()), ntsc = fpsDen == 1001
        let rate = "<rate><timebase>\(timebase)</timebase><ntsc>\(ntsc ? "TRUE" : "FALSE")</ntsc></rate>"
        func fr(_ s: Double) -> Int { Int((s * Double(timebase)).rounded()) }   // frames at the nominal rate, as FCP counts them
        let w = first?.width ?? 1920, h = first?.height ?? 1080

        var defined = Set<String>()
        func file(_ id: String, path: String, duration: Double, width: Int?, height: Int?, audio: Bool, video: Bool) -> String {
            if defined.contains(id) { return "<file id=\"file-\(esc(id))\"/>" }
            defined.insert(id)
            var m = ""
            if video, let width, let height {
                m += "<video><samplecharacteristics>\(rate)<width>\(width)</width><height>\(height)</height></samplecharacteristics></video>"
            }
            if audio { m += "<audio><samplecharacteristics><depth>16</depth><samplerate>48000</samplerate></samplecharacteristics><channelcount>2</channelcount></audio>" }
            return "<file id=\"file-\(esc(id))\"><name>\(esc((path as NSString).lastPathComponent))</name><pathurl>\(esc(pathURL(path)))</pathurl>\(rate)<duration>\(fr(duration))</duration><media>\(m)</media></file>"
        }
        var n = 0
        func clip(_ name: String, start: Int, end: Int, inF: Int, fileXML: String, fileDur: Double, extra: String = "") -> String {
            n += 1
            return "<clipitem id=\"clipitem-\(n)\"><name>\(esc(name))</name><enabled>TRUE</enabled><duration>\(fr(fileDur))</duration>\(rate)<start>\(start)</start><end>\(end)</end><in>\(inF)</in><out>\(inF + end - start)</out>\(fileXML)\(extra)</clipitem>"
        }

        // V1 and A1: the cut. Cumulative rounding so no clip drifts.
        var v1 = "", a1 = "", t = 0.0
        let punches = p.placedPunches
        for c in p.clips {
            let s = fr(t), e = fr(t + c.duration)
            defer { t += c.duration }
            guard e > s, let va = p.asset(c.videoAsset), let aa = p.asset(c.assetId) else { continue }
            // Effect Controls when the clip has them (they replace the zoom keyframes on that clip), else the zooms.
            let motion = p.motion(of: c).map { Self.controls($0, src0: c.srcIn, frames: e - s, fr: fr) }
                ?? Self.motion(p, punches: punches, from: t, length: c.duration, frames: e - s, fr: fr)
            v1 += clip(va.name, start: s, end: e, inF: fr(c.videoStart),
                       fileXML: file(va.id, path: va.path, duration: va.duration, width: va.width, height: va.height, audio: va.hasAudio, video: true),
                       fileDur: va.duration, extra: motion)
            if aa.hasAudio {
                a1 += clip(aa.name, start: s, end: e, inF: fr(c.srcIn),
                           fileXML: file(aa.id, path: aa.path, duration: aa.duration, width: aa.width, height: aa.height, audio: true, video: true),
                           fileDur: aa.duration)
            }
        }
        // V2 and up: B-roll on the track it sits on (an overlap on one track gets a track of its own above).
        let maxTrack = p.overlays.map(\.videoTrack).max() ?? 2
        var bLanes: [[(end: Int, xml: String)]] = Array(repeating: [], count: maxTrack - 1)
        for (o, start) in p.placedOverlays.sorted(by: { $0.start < $1.start }) {
            guard let a = p.asset(o.assetId) else { continue }
            let len = min(o.duration, p.duration - start)
            let s = fr(start), e = fr(start + len)
            guard e > s else { continue }
            let x = clip(a.name, start: s, end: e, inF: fr(o.srcIn),
                         fileXML: file(a.id, path: a.path, duration: a.duration, width: a.width, height: a.height, audio: a.hasAudio, video: true), fileDur: a.duration,
                         extra: o.motion.map { Self.controls($0, src0: o.srcIn, frames: e - s, fr: fr) } ?? "")
            let k = o.videoTrack - 2
            if let i = bLanes[k].firstIndex(where: { $0.end <= s }) { bLanes[k][i].end = e; bLanes[k][i].xml += x } else { bLanes[k].append((e, x)) }
        }
        // V3+: graphics, a new track wherever two overlap.
        var gLanes: [(end: Int, xml: String)] = []
        for (g, start) in p.placedGraphics.sorted(by: { $0.start < $1.start }) {
            guard g.status == .ready, let movie = g.movie, FileManager.default.fileExists(atPath: movie) else { continue }
            let s = fr(start), e = fr(min(p.duration, start + g.duration))
            guard e > s else { continue }
            let gs = p.graphicSize
            let x = clip(g.label, start: s, end: e, inF: 0,
                         fileXML: file(g.id + "-v\(g.version)", path: movie, duration: g.duration, width: Int(gs.width), height: Int(gs.height), audio: false, video: true),
                         fileDur: g.duration)
            if let i = gLanes.firstIndex(where: { $0.end <= s }) { gLanes[i].end = e; gLanes[i].xml += x } else { gLanes.append((e, x)) }
        }
        // A2+: music and sound effects.
        var sLanes: [(end: Int, xml: String)] = []
        for (snd, start) in p.placedSounds.sorted(by: { $0.start < $1.start }) {
            let len = min(snd.duration, p.duration - start)
            let s = fr(start), e = fr(start + len)
            guard e > s else { continue }
            let level = String(format: "%.4f", pow(10, snd.gainDb / 20))
            let gain = "<filter><effect><name>Audio Levels</name><effectid>audiolevels</effectid><effectcategory>audiolevels</effectcategory><effecttype>audiolevels</effecttype><mediatype>audio</mediatype><parameter><parameterid>level</parameterid><name>Level</name><valuemin>0</valuemin><valuemax>3.98109</valuemax><value>\(level)</value></parameter></effect></filter>"
            let x = clip(snd.name, start: s, end: e, inF: fr(snd.srcIn),
                         fileXML: file("snd-" + snd.path, path: snd.path, duration: Sound.probeDuration(snd.path) ?? snd.srcIn + snd.duration, width: nil, height: nil, audio: true, video: false),
                         fileDur: Sound.probeDuration(snd.path) ?? snd.srcIn + snd.duration, extra: gain)
            if let i = sLanes.firstIndex(where: { $0.end <= s }) { sLanes[i].end = e; sLanes[i].xml += x } else { sLanes.append((e, x)) }
        }

        func track(_ items: String) -> String { "<track>\(items)<enabled>TRUE</enabled><locked>FALSE</locked></track>" }
        var video = track(v1)
        for lanes in bLanes { video += lanes.isEmpty ? track("") : lanes.map { track($0.xml) }.joined() }
        for l in gLanes { video += track(l.xml) }
        var audio = track(a1)
        for l in sLanes { audio += track(l.xml) }
        let format = "<format><samplecharacteristics>\(rate)<width>\(w)</width><height>\(h)</height><pixelaspectratio>square</pixelaspectratio></samplecharacteristics></format>"
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE xmeml>
        <xmeml version="4"><sequence id="sequence-1"><name>\(esc(p.name))</name><duration>\(fr(p.duration))</duration>\(rate)<timecode>\(rate)<string>00:00:00:00</string><frame>0</frame><displayformat>NDF</displayformat></timecode><media><video>\(format)\(video)</video><audio><numOutputChannels>2</numOutputChannels>\(audio)</audio></media></sequence></xmeml>
        """
    }

    /// Effect Controls as Premiere's Basic Motion (scale, position, rotation) and Opacity, keyframes included.
    static func controls(_ m: EffectControls, src0: Double, frames: Int, fr: (Double) -> Int) -> String {
        guard !m.isIdentity else { return "" }
        func param(_ id: String, _ name: String, _ prm: MotionParam, _ v: (Double) -> String) -> String {
            guard let keys = prm.keys, !keys.isEmpty else { return "<parameter><parameterid>\(id)</parameterid><name>\(name)</name><value>\(v(prm.value))</value></parameter>" }
            let ks = keys.map { "<keyframe><when>\(max(0, min(frames - 1, fr($0.t - src0))))</when><value>\(v($0.v))</value></keyframe>" }.joined()
            return "<parameter><parameterid>\(id)</parameterid><name>\(name)</name>\(ks)</parameter>"
        }
        // FCP's centre is in half-frame units from the middle, down positive; keys of x and y are merged.
        let times = Array(Set((m.x.keys ?? []).map(\.t) + (m.y.keys ?? []).map(\.t))).sorted()
        let center: String
        if times.isEmpty {
            center = "<parameter><parameterid>center</parameterid><name>Center</name><value><horiz>\(String(format: "%.4f", m.x.value * 2))</horiz><vert>\(String(format: "%.4f", m.y.value * 2))</vert></value></parameter>"
        } else {
            center = "<parameter><parameterid>center</parameterid><name>Center</name>" + times.map { t in
                "<keyframe><when>\(max(0, min(frames - 1, fr(t - src0))))</when><value><horiz>\(String(format: "%.4f", m.x.at(t) * 2))</horiz><vert>\(String(format: "%.4f", m.y.at(t) * 2))</vert></value></keyframe>"
            }.joined() + "</parameter>"
        }
        var out = "<filter><effect><name>Basic Motion</name><effectid>basic</effectid><effectcategory>motion</effectcategory><effecttype>motion</effecttype><mediatype>video</mediatype>"
            + param("scale", "Scale", m.scale) { String(format: "%.2f", $0) } + center
            + param("rotation", "Rotation", m.rotation) { String(format: "%.2f", $0) } + "</effect></filter>"
        if m.opacity != MotionParam(100) {
            out += "<filter><effect><name>Opacity</name><effectid>opacity</effectid><effectcategory>motion</effectcategory><effecttype>motion</effecttype><mediatype>video</mediatype>"
                + param("opacity", "opacity", m.opacity) { String(format: "%.1f", $0) } + "</effect></filter>"
        }
        return out
    }

    /// Basic Motion keyframes for the zooms over one clip (scale in %, centre so the zoom aims where it should).
    static func motion(_ p: Project, punches: [(punch: Punch, start: Double)], from: Double, length: Double, frames: Int, fr: (Double) -> Int) -> String {
        guard !punches.isEmpty else { return "" }
        // Sample the zoom at the clip's start, end and every punch edge inside it.
        var times = [from, from + length - 0.001]
        for z in punches where z.start > from && z.start < from + length {
            times.append(z.start)
            // A hard punch: hold the old size up to the frame before it.
            if z.punch.ramp <= 0.01, z.start - 1.0 / 30 > from { times.append(z.start - 1.0 / 30) }
            if z.punch.ramp > 0.01 { times.append(min(from + length - 0.001, z.start + z.punch.ramp)) }
        }
        times.sort()
        let samples = times.map { ($0, p.zoom(at: $0, punches)) }
        guard samples.contains(where: { abs($0.1.0 - 1) > 1e-3 }) else { return "" }
        func key(_ t: Double, _ v: String) -> String { "<keyframe><when>\(max(0, min(frames - 1, fr(t - from))))</when><value>\(v)</value></keyframe>" }
        // A point (cx, cy) of the frame stays put when the picture grows by z around the centre moved by
        // (0.5 − c)(z − 1); FCP's centre is in half-frame units from the middle.
        let scale = samples.map { key($0.0, String(format: "%.2f", $0.1.0 * 100)) }.joined()
        let center = samples.map { s in
            let (z, cx, cy) = s.1
            return key(s.0, String(format: "<horiz>%.4f</horiz><vert>%.4f</vert>", (0.5 - cx) * (z - 1) * 2, (0.5 - cy) * (z - 1) * 2))
        }.joined()
        return "<filter><effect><name>Basic Motion</name><effectid>basic</effectid><effectcategory>motion</effectcategory><effecttype>motion</effecttype><mediatype>video</mediatype>"
            + "<parameter><parameterid>scale</parameterid><name>Scale</name><valuemin>0</valuemin><valuemax>1000</valuemax>\(scale)</parameter>"
            + "<parameter><parameterid>center</parameterid><name>Center</name>\(center)</parameter></effect></filter>"
    }
}

extension MediaAsset {
    var name: String { (path as NSString).lastPathComponent }
}
