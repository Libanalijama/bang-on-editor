import CoreGraphics
import Foundation
import Vision

/// Who is talking in each angle: faces and how open their mouths are, a few times a second.
/// Frames come from ffmpeg (hardware decode, scaled down); faces and lips from Apple's Vision.
public enum FaceActivity {
    public struct Face: Codable {
        public var x: Float; public var y: Float; public var h: Float; public var open: Float
        /// Vision's confidence in the face's landmarks; low when a hand, cup or mic covers the mouth.
        public var conf: Float?
    }

    public struct Track: Codable {
        public var fps: Double
        public var frames: [[Face]]

        /// Most a mouth moved during the span (angle time): the spread of mouth-openness of each face
        /// position, taking the liveliest one.
        public func activity(_ s: TimeSpan) -> Double {
            let i0 = max(0, Int(s.start * fps)), i1 = min(frames.count, Int(s.end * fps) + 1)
            guard i1 - i0 >= 2 else { return 0 }
            var bins: [Int: [Float]] = [:]
            for f in frames[i0..<i1] { for face in f where (face.conf ?? 1) >= FaceActivity.minConfidence { bins[Int(face.x * 10), default: []].append(face.open) } }
            var best = 0.0
            for (_, v) in bins where v.count >= max(2, (i1 - i0) / 3) {
                // Mean frame-to-frame change: talking mouths open and close; a smile or a yawn doesn't.
                // Each step is capped: a can or a hand crossing the mouth makes one big jump, talking many small ones.
                let d = zip(v, v.dropFirst()).map { min(FaceActivity.maxStep, abs(Double($1 - $0))) }
                best = max(best, d.reduce(0, +) / Double(d.count))
            }
            return best
        }

        /// How many people this angle usually shows.
        public var people: Int {
            let counts = frames.map(\.count).filter { $0 > 0 }.sorted()
            return counts.isEmpty ? 0 : counts[counts.count / 2]
        }
    }

    static let minConfidence: Float = 0.6
    static let maxStep = 0.05

    /// Measures a whole file. `progress` gets 0…1.
    public static func measure(path: String, duration: Double, fps: Double = 10, width maxWidth: Int = 1280,
                               progress: ((Double) -> Void)? = nil) throws -> Track {
        let ffmpeg = try Tools.require("ffmpeg")
        // Height from the file's shape, kept even.
        let probe = try? run(try Tools.require("ffprobe"), ["-v", "error", "-select_streams", "v:0", "-show_entries",
                                                           "stream=width,height", "-of", "csv=p=0", path])
        let wh = (probe?.stdout ?? "").trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").compactMap { Int($0) }
        // Full resolution up to 1280 wide: lips need the pixels (720p is read as it is).
        let width = wh.count == 2 && wh[0] > 0 ? min(maxWidth, wh[0]) / 2 * 2 : maxWidth
        let height = wh.count == 2 && wh[0] > 0 ? (width * wh[1] / wh[0]) / 2 * 2 : width * 9 / 16
        // Scale on the GPU (about twice as fast on 4K); plain decoding if this Mac's ffmpeg can't.
        let gpu = ["-v", "error", "-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld", "-i", path, "-an",
                   "-vf", "fps=\(fps),scale_vt=w=\(width):h=\(height),hwdownload,format=nv12,format=gray", "-f", "rawvideo", "-"]
        let cpu = ["-v", "error", "-hwaccel", "videotoolbox", "-i", path, "-an",
                   "-vf", "fps=\(fps),scale=\(width):\(height)", "-pix_fmt", "gray", "-f", "rawvideo", "-"]
        let t = try read(ffmpeg, gpu, width: width, height: height, fps: fps, duration: duration, progress: progress)
        if !t.frames.isEmpty || duration < 1 { return t }
        return try read(ffmpeg, cpu, width: width, height: height, fps: fps, duration: duration, progress: progress)
    }

    static func read(_ ffmpeg: String, _ args: [String], width: Int, height: Int, fps: Double, duration: Double,
                     progress: ((Double) -> Void)?) throws -> Track {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let fh = pipe.fileHandleForReading
        let frameBytes = width * height
        var frames: [[Face]] = []
        var buf = Data()
        let total = max(1, Int(duration * fps))
        let space = CGColorSpaceCreateDeviceGray()
        while true {
            let chunk = fh.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            buf.append(chunk)
            while buf.count >= frameBytes {
                let frame = buf.prefix(frameBytes)
                buf.removeFirst(frameBytes)
                frames.append(faces(in: Data(frame), width: width, height: height, space: space))
                if frames.count % 20 == 0 { progress?(min(1, Double(frames.count) / Double(total))) }
            }
        }
        p.waitUntilExit()
        progress?(1)
        return Track(fps: fps, frames: frames)
    }

    static func faces(in data: Data, width: Int, height: Int, space: CGColorSpace) -> [Face] {
        guard let provider = CGDataProvider(data: data as CFData),
              let img = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                                space: space, bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil,
                                shouldInterpolate: false, intent: .defaultIntent)
        else { return [] }
        let req = VNDetectFaceLandmarksRequest()
        try? VNImageRequestHandler(cgImage: img, options: [:]).perform([req])
        return (req.results ?? []).compactMap { f in
            let b = f.boundingBox
            guard b.height > 0.04 else { return nil }              // too small to read lips
            var open: Float = 0
            if let lips = f.landmarks?.innerLips?.normalizedPoints, lips.count >= 4 {
                let ys = lips.map { Float($0.y) }
                open = (ys.max()! - ys.min()!)                       // fraction of the face's height
            }
            return Face(x: Float(b.midX), y: Float(b.midY), h: Float(b.height), open: open, conf: f.landmarks?.confidence)
        }
    }

    /// Cached per file next to its analysis.
    public static func load(_ dir: String) -> Track? {
        FileManager.default.contents(atPath: dir + "/faces.json").flatMap { try? JSONDecoder().decode(Track.self, from: $0) }
    }
    public static func save(_ t: Track, _ dir: String) {
        try? JSONEncoder().encode(t).write(to: URL(fileURLWithPath: dir + "/faces.json"))
    }
}
