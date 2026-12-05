import AVFoundation
import Foundation
import ImageIO
import Vision

/// Seeing motion, frame by frame: how things enter and settle. Used two ways:
/// - on our own graphics, to catch bouncy, springy entrances before the editor sees them;
/// - on a reference video, to measure how its on-screen text moves, so a designer can copy the motion
///   and not only the look.
public enum Motion {
    // MARK: Our graphics

    /// Eases that bounce or overshoot. Allowed only when the brief asks for that feel.
    static let bouncy = ["back.out", "back.inout", "back.in", "back(", "elastic", "bounce", "custombounce", "customwiggle", "wiggle", "rough"]
    static let wantsBounce = ["bounc", "spring", "elastic", "overshoot", "wobble", "jiggle", "playful"]

    /// Bouncy eases written in the graphic's files, unless the brief asked for them.
    public static func bouncyEases(in dir: String, brief: String) -> [String] {
        let b = brief.lowercased()
        if wantsBounce.contains(where: { b.contains($0) }) { return [] }
        var found: [String] = []
        let fm = FileManager.default
        var files = [dir + "/index.html"]
        if let subs = try? fm.contentsOfDirectory(atPath: dir + "/compositions") { files += subs.filter { $0.hasSuffix(".html") }.map { dir + "/compositions/" + $0 } }
        for f in files {
            guard let s = (try? String(contentsOfFile: f, encoding: .utf8))?.lowercased() else { continue }
            for e in bouncy where s.contains(e) { found.append("\(e) in \((f as NSString).lastPathComponent)") }
        }
        return Array(Set(found)).sorted()
    }

    /// The visible part of a transparent render, frame by frame: its area (share of the frame) and the centre
    /// and size of its bounding box (shares of the frame), at 30 fps.
    public struct Sample { public var t: Double; public var area: Double; public var cx: Double; public var cy: Double; public var w: Double; public var h: Double }

    public static func alphaTrack(_ movie: String, fps: Int = 30) -> [Sample] {
        guard let ffmpeg = Tools.find("ffmpeg") else { return [] }
        let W = 160, H = 90
        guard let r = try? runData(ffmpeg, ["-v", "error", "-i", movie, "-vf", "fps=\(fps),alphaextract,scale=\(W):\(H)",
                                            "-f", "rawvideo", "-pix_fmt", "gray", "-"], timeout: 300) else { return [] }
        let bytes = [UInt8](r), per = W * H
        var out: [Sample] = []
        var i = 0
        while (i + 1) * per <= bytes.count {
            var n = 0, x0 = W, x1 = -1, y0 = H, y1 = -1
            let base = i * per
            for y in 0..<H { for x in 0..<W where bytes[base + y * W + x] > 40 {
                n += 1; x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
            } }
            let t = Double(i) / Double(fps)
            if n == 0 { out.append(Sample(t: t, area: 0, cx: 0.5, cy: 0.5, w: 0, h: 0)) }
            else {
                out.append(Sample(t: t, area: Double(n) / Double(per), cx: Double(x0 + x1 + 1) / 2 / Double(W), cy: Double(y0 + y1 + 1) / 2 / Double(H),
                                  w: Double(x1 - x0 + 1) / Double(W), h: Double(y1 - y0 + 1) / Double(H)))
            }
            i += 1
        }
        return out
    }

    /// Overshoots: something grows past its final size (or slides past its final place) and comes back, then
    /// holds still. Exits (the last 0.8 s) are not judged. Returns plain-English findings.
    public static func overshoots(_ s: [Sample]) -> [String] {
        guard s.count > 12 else { return [] }
        let end = (s.last?.t ?? 0) - 0.8
        var found: [String] = []
        var i = 1
        while i < s.count - 10, s[i].t < end {
            // A local peak in size…
            let a = s[i].w * s[i].h
            if a > 0.0005, a >= s[i - 1].w * s[i - 1].h, a > s[i + 1].w * s[i + 1].h {
                // …that falls back by more than 4% within 0.4 s and then holds (±1.5%) for 0.3 s.
                let window = s[(i + 1)...min(s.count - 1, i + 12)]
                if let low = window.min(by: { $0.w * $0.h < $1.w * $1.h }), let j = s.firstIndex(where: { $0.t == low.t }) {
                    let settled = low.w * low.h
                    let hold = s[j..<min(s.count, j + 9)].map { $0.w * $0.h }
                    let steady = hold.count >= 6 && (hold.max()! - hold.min()!) / max(1e-6, settled) < 0.015
                    let drop = (a - settled) / max(1e-6, settled)
                    if drop > 0.04, steady, s[i - 1].w * s[i - 1].h < a {
                        found.append(String(format: "grows %.0f%% past its final size at %.2f s and shrinks back (a bouncy pop)", drop * 100, s[i].t))
                        i = j + 9; continue
                    }
                }
            }
            i += 1
        }
        return found
    }

    // MARK: Reference video

    /// One piece of on-screen text in a reference and how it came in.
    public struct Entrance: Codable, Equatable {
        public var at: Double            // when it starts appearing (seconds into the reference)
        public var text: String
        public var duration: Double      // how long the entrance takes until it holds still
        public var moveX: Double, moveY: Double   // how far it travels, as shares of the frame (+ right / + down)
        public var scaleFrom: Double     // starting size relative to the final size (1 = no zoom)
        public var overshoot: Double     // how far past its final size or place it goes (0 = settles cleanly)
        public var fade: Bool            // it fades in (it is readable before it stops moving)
        public var strip: String?        // a contact strip of the entrance, frame by frame
        public var summary: String {
            var parts: [String] = []
            if abs(moveY) > 0.01 { parts.append(String(format: "slides %@ %.0f%% of the frame", moveY < 0 ? "up" : "down", abs(moveY) * 100)) }
            if abs(moveX) > 0.01 { parts.append(String(format: "slides %@ %.0f%%", moveX < 0 ? "left" : "right", abs(moveX) * 100)) }
            if abs(scaleFrom - 1) > 0.05 { parts.append(String(format: "scales from %.0f%%", scaleFrom * 100)) }
            if parts.isEmpty { parts.append(fade ? "fades in on the spot" : "cuts in") }
            let settle = overshoot > 0.03 ? String(format: ", overshoots %.0f%% then settles", overshoot * 100) : ", settles smoothly with no bounce"
            return String(format: "%.1f s: “%@” %@ over %.2f s%@", at, text, parts.joined(separator: " and "), duration, settle)
        }
    }

    /// Finds text appearing in the first `seconds` of a reference and measures each entrance at 30 fps.
    /// Strips of the frames are written to `workDir`.
    public static func referenceEntrances(_ path: String, workDir: String, seconds: Double = 180, maxEntrances: Int = 8) async -> [Entrance] {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let length = (try? await asset.load(.duration).seconds) ?? 0
        let limit = min(seconds, length)
        guard limit > 1 else { return [] }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 640, height: 640)
        gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero

        // 1. Scan at 4 fps for text that wasn't there a moment ago.
        var prev: Set<String> = [], starts: [(Double, String)] = []
        var t = 0.0
        while t < limit {
            let lines = await textBoxes(gen, at: t).map(\.text)
            let now = Set(lines.map { $0.lowercased() })
            if let new = lines.first(where: { !prev.contains($0.lowercased()) && $0.count >= 3 }),
               starts.last.map({ t - $0.0 > 1.0 }) ?? true {
                starts.append((t, new))
            }
            prev = now
            t += 0.25
        }
        // 2. Each entrance at 30 fps, from a little before it was first read.
        var out: [Entrance] = []
        try? FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
        for (k, (t0, text)) in starts.prefix(maxEntrances).enumerated() {
            let from = max(0, t0 - 0.5)
            var track: [(Double, CGRect)] = []
            var frames: [CGImage] = []
            var tt = from
            while tt < min(limit, from + 1.6) {
                if let img = try? await gen.image(at: CMTime(seconds: tt, preferredTimescale: 600)).image {
                    if frames.count < 24, track.count % 2 == 0 { frames.append(img) }
                    if let box = await textBoxes(gen, at: tt, image: img).first(where: { $0.text.lowercased() == text.lowercased() || similar($0.text, text) })?.box {
                        track.append((tt, box))
                    }
                }
                tt += 1.0 / 30
            }
            guard let last = track.last else { continue }
            let first = track[0]
            // Settled: the first time the box stops changing (within 0.5% of the frame).
            var settleAt = last.0
            for i in track.indices.dropFirst() where abs(track[i].1.midX - last.1.midX) < 0.005 && abs(track[i].1.midY - last.1.midY) < 0.005
                && abs(track[i].1.width - last.1.width) / max(0.01, last.1.width) < 0.02 {
                settleAt = track[i].0; break
            }
            let maxW = track.map(\.1.width).max() ?? last.1.width
            let pastY = track.map { ($0.1.midY - last.1.midY) * (first.1.midY > last.1.midY ? -1 : 1) }.max() ?? 0
            let overshoot = max(maxW / max(0.01, last.1.width) - 1, pastY)
            let strip = workDir + "/entrance-\(k + 1).jpg"
            writeStrip(frames, to: strip)
            out.append(Entrance(at: (t0 * 100).rounded() / 100, text: String(text.prefix(40)), duration: max(1.0 / 30, settleAt - first.0),
                                moveX: last.1.midX - first.1.midX, moveY: -(last.1.midY - first.1.midY),
                                scaleFrom: first.1.width / max(0.01, last.1.width), overshoot: max(0, overshoot),
                                fade: track.count > 3 && first.0 > from + 0.05, strip: FileManager.default.fileExists(atPath: strip) ? strip : nil))
        }
        return out
    }

    static func similar(_ a: String, _ b: String) -> Bool {
        let x = a.lowercased(), y = b.lowercased()
        return x.contains(y.prefix(6)) || y.contains(x.prefix(6))
    }

    /// Text lines on a frame with their boxes (shares of the frame, origin bottom left).
    static func textBoxes(_ gen: AVAssetImageGenerator, at t: Double, image: CGImage? = nil) async -> [(text: String, box: CGRect)] {
        var img = image
        if img == nil { img = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image }
        guard let img else { return [] }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: img).perform([req])
        return (req.results ?? []).compactMap { o in
            guard let s = o.topCandidates(1).first, s.confidence > 0.4 else { return nil }
            return (s.string.trimmingCharacters(in: .whitespaces), o.boundingBox)
        }
    }

    static func writeStrip(_ frames: [CGImage], to path: String) {
        guard let f = frames.first, !frames.isEmpty else { return }
        let cols = min(6, frames.count), rows = (frames.count + cols - 1) / cols
        let w = 320, h = max(1, Int(Double(f.height) / Double(f.width) * 320))
        guard let ctx = CGContext(data: nil, width: cols * w, height: rows * h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        for (i, img) in frames.enumerated() {
            let x = (i % cols) * w, y = (rows - 1 - i / cols) * h
            ctx.draw(img, in: CGRect(x: x, y: y, width: w, height: h))
        }
        guard let out = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }
}

/// Runs a tool and returns its raw standard output.
func runData(_ tool: String, _ args: [String], timeout: TimeInterval) throws -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    var data = Data()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
    try p.run()
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    if p.isRunning { p.terminate() }
    p.waitUntilExit()
    done.wait()
    return data
}
