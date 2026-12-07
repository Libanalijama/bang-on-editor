import AVFoundation
import CoreGraphics
import Foundation

/// A graphic made longer than its render stays on screen longer and then plays its exit, as when a title is
/// stretched in an editor: it freezes on the last moment it is fully on screen, not on its (often empty) last frame.
public enum GraphicHold {
    nonisolated(unsafe) private static var lengths: [String: Double] = [:]
    nonisolated(unsafe) private static var holds: [String: Double] = [:]
    private static let lock = NSLock()

    /// The render's own length in seconds (cached).
    public static func length(_ path: String) -> Double? {
        lock.lock(); if let l = lengths[path] { lock.unlock(); return l }; lock.unlock()
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let l = AVURLAsset(url: URL(fileURLWithPath: path)).duration.seconds
        guard l.isFinite, l > 0 else { return nil }
        lock.lock(); lengths[path] = l; lock.unlock()
        return l
    }

    /// Where the hold goes: the latest moment, before any exit, when the graphic covers (nearly) as much of the
    /// frame as it ever does, measured from its transparency. Falls back to a second before the end.
    public static func holdPoint(_ path: String) -> Double {
        lock.lock(); if let h = holds[path] { lock.unlock(); return h }; lock.unlock()
        guard let len = length(path) else { return 0 }
        var h = max(len / 2, len - 1)
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path)))
        gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
        gen.maximumSize = CGSize(width: 160, height: 90)
        let times = stride(from: len - 0.05, through: len * 0.3, by: -0.1).map { $0 }
        var cover: [(t: Double, a: Double)] = []
        for t in times {
            guard let img = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil) else { continue }
            cover.append((t, alpha(img)))
        }
        if let top = cover.map(\.a).max(), top > 0.0005, let best = cover.first(where: { $0.a >= top * 0.92 }) { h = best.t }
        lock.lock(); holds[path] = h; lock.unlock()
        return h
    }

    /// Share of the frame the image covers (mean alpha).
    static func alpha(_ img: CGImage) -> Double {
        let w = img.width, hh = img.height
        var px = [UInt8](repeating: 0, count: w * hh * 4)
        guard let ctx = CGContext(data: &px, width: w, height: hh, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: hh))
        var sum = 0
        for i in stride(from: 3, to: px.count, by: 4) { sum += Int(px[i]) }
        return Double(sum) / Double(w * hh * 255)
    }

    /// The moment of the render shown `local` seconds into a graphic shown for `shown` seconds.
    public static func renderTime(_ local: Double, shown: Double, render len: Double, hold h: Double) -> Double {
        let extra = shown - len
        guard extra > 0.04 else { return local }
        if local < h { return local }
        if local < h + extra { return h }
        return local - extra
    }
}
