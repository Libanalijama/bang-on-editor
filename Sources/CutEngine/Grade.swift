import AppKit
import AVFoundation
import CoreImage
import Foundation

/// A colour grade for the story footage (B-roll and graphics are left alone). Preview and export run the
/// same Core Image filters inside one compositor, so what you see is what you export.
public struct ColorGrade: Codable, Equatable {
    /// Exposure in stops (0 = as shot).
    public var exposure = 0.0
    /// 1 = as shot; 1.1 = a little more contrast.
    public var contrast = 1.0
    /// 1 = as shot; 0 = black and white.
    public var saturation = 1.0
    /// Warmth: + warmer (orange), − cooler (blue). Roughly hundreds of kelvin: 1 ≈ 500 K.
    public var warmth = 0.0
    /// Tint: + magenta, − green.
    public var tint = 0.0
    /// 0 = none … 1 = strong darkening of the corners.
    public var vignette = 0.0
    /// A .cube LUT file (3D), applied after the other adjustments, mixed in by `lutAmount`.
    public var lut: String?
    public var lutAmount = 1.0
    /// Per-camera fixes so every angle matches (asset id → red, green, blue gains and an exposure offset).
    public var cameras: [String: CameraMatch] = [:]

    public struct CameraMatch: Codable, Equatable {
        public var r = 1.0, g = 1.0, b = 1.0, exposure = 0.0
        public init(r: Double = 1, g: Double = 1, b: Double = 1, exposure: Double = 0) { self.r = r; self.g = g; self.b = b; self.exposure = exposure }
    }

    public init() {}

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 1
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 1
        warmth = try c.decodeIfPresent(Double.self, forKey: .warmth) ?? 0
        tint = try c.decodeIfPresent(Double.self, forKey: .tint) ?? 0
        vignette = try c.decodeIfPresent(Double.self, forKey: .vignette) ?? 0
        lut = try c.decodeIfPresent(String.self, forKey: .lut)
        lutAmount = try c.decodeIfPresent(Double.self, forKey: .lutAmount) ?? 1
        cameras = try c.decodeIfPresent([String: CameraMatch].self, forKey: .cameras) ?? [:]
    }

    /// True when it changes the picture at all.
    public var isActive: Bool {
        abs(exposure) > 1e-3 || abs(contrast - 1) > 1e-3 || abs(saturation - 1) > 1e-3 || abs(warmth) > 1e-3
            || abs(tint) > 1e-3 || vignette > 1e-3 || (lut != nil && lutAmount > 1e-3) || !cameras.isEmpty
    }

    /// Named starting points. Applied over the camera matching, which stays.
    public static func look(_ name: String) -> ColorGrade? {
        var g = ColorGrade()
        switch name.lowercased() {
        case "natural", "clean": g.contrast = 1.06; g.saturation = 1.05
        case "warm": g.contrast = 1.06; g.saturation = 1.05; g.warmth = 0.8
        case "cool": g.contrast = 1.06; g.warmth = -0.7; g.saturation = 0.97
        case "cinematic", "film": g.contrast = 1.14; g.saturation = 0.88; g.warmth = 0.35; g.vignette = 0.35; g.exposure = -0.1
        case "punchy", "vivid", "youtube": g.contrast = 1.15; g.saturation = 1.22; g.exposure = 0.05
        case "moody", "dark": g.contrast = 1.18; g.saturation = 0.8; g.exposure = -0.25; g.vignette = 0.5; g.warmth = -0.2
        case "bw", "black and white", "mono": g.saturation = 0; g.contrast = 1.2
        case "none", "off", "reset": break
        default: return nil
        }
        return g
    }

    /// The grade applied to one frame of camera `asset`.
    public func apply(_ image: CIImage, asset: String?) -> CIImage {
        var img = image
        if let a = asset, let m = cameras[a] {
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: CGFloat(m.r), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(m.g), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(m.b), w: 0)])
            if abs(m.exposure) > 1e-3 { img = img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: m.exposure]) }
        }
        if abs(exposure) > 1e-3 { img = img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposure]) }
        if abs(warmth) > 1e-3 || abs(tint) > 1e-3 {
            // Telling Core Image the light was bluer than it was warms the picture.
            img = img.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: CGFloat(6500 + warmth * 500), y: CGFloat(tint * 20)),
                "inputTargetNeutral": CIVector(x: 6500, y: 0)])
        }
        if abs(contrast - 1) > 1e-3 || abs(saturation - 1) > 1e-3 {
            img = img.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: contrast, kCIInputSaturationKey: saturation])
        }
        if let lut, lutAmount > 1e-3, let cube = LUT.load(lut) {
            let graded = img.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": cube.size, "inputCubeData": cube.data,
                "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB)!])
            img = lutAmount >= 0.999 ? graded : graded.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: img, kCIInputTimeKey: 1 - lutAmount])
        }
        if vignette > 1e-3 {
            let e = image.extent
            img = img.applyingFilter("CIVignetteEffect", parameters: [
                kCIInputCenterKey: CIVector(x: e.midX, y: e.midY), kCIInputRadiusKey: max(e.width, e.height) * 0.62,
                kCIInputIntensityKey: vignette, "inputFalloff": 0.6])
        }
        return img.cropped(to: image.extent)
    }
}

/// .cube 3D LUTs, read once and kept.
public enum LUT {
    public struct Cube { public var size: Int; public var data: Data }
    nonisolated(unsafe) static var cache: [String: Cube] = [:]
    static let lock = NSLock()

    public static func load(_ path: String) -> Cube? {
        lock.lock(); defer { lock.unlock() }
        if let c = cache[path] { return c }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var size = 0, values: [Float] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            if t.hasPrefix("LUT_3D_SIZE") { size = Int(t.split(separator: " ").last ?? "") ?? 0; continue }
            let parts = t.split(separator: " ").compactMap { Float($0) }
            if parts.count == 3 { values += parts + [1] }
        }
        guard size > 1, values.count == size * size * size * 4 else { return nil }
        let c = Cube(size: size, data: values.withUnsafeBufferPointer { Data(buffer: $0) })
        cache[path] = c
        return c
    }
}

// MARK: - Compositor

/// An instruction that knows which tracks carry story footage, and from which camera, in its stretch.
/// It is its own class, not a subclass of AVFoundation's instruction: an AVPlayerItem copies its video composition,
/// and the copy turns a subclass back into a plain instruction, so the preview lost the speaker box, effects, grade
/// and transitions while the export kept them. Objects of a custom class are passed through as they are.
public final class GradedInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    public var timeRange = CMTimeRange.zero
    public var layerInstructions: [AVVideoCompositionLayerInstruction] = []
    public var enablePostProcessing: Bool { false }
    public var containsTweening: Bool { true }
    public var requiredSourceTrackIDs: [NSValue]? { layerInstructions.map { NSNumber(value: $0.trackID) } }
    public var passthroughTrackID: CMPersistentTrackID { kCMPersistentTrackID_Invalid }
    public var grade = ColorGrade()
    /// Track → camera asset id, for the layers that get the grade.
    public var graded: [CMPersistentTrackID: String] = [:]
    /// Subtitles burned in on top (export only; the preview draws its own).
    public var burn: SubtitleBurn?
    /// Track → a look on that shot only (B-roll effects).
    public var effects: [CMPersistentTrackID: String] = [:]
    /// Transitions on the finished frame: centre time on the timeline, kind, length.
    public var transitions: [(at: Double, kind: String, duration: Double)] = []
    /// Speaker-in-a-box: these story tracks are drawn last, shrunk into a box on the right, while a card graphic is
    /// up from `pipFrom` to `pipTo` (timeline seconds).
    public var pipTracks: Set<CMPersistentTrackID> = []
    public var pipFrom = 0.0, pipTo = 0.0
    /// Effect Controls per track: the motion, and what to add to timeline seconds to get the clip's source time.
    public var motions: [CMPersistentTrackID: (motion: EffectControls, offset: Double)] = [:]
}

/// Looks on one shot and quick transitions, drawn by the compositor. All are deterministic in time, so the
/// preview, a still and the export show the same frame.
public enum ClipEffect {
    public static let names = ["bw", "flicker", "sepia", "blur", "vignette", "warm", "cool", "punchy"]
    /// What the editor's Effects panel shows for each.
    public static let labels: [String: String] = ["bw": "Black & White", "flicker": "Old Film Flicker", "sepia": "Sepia",
        "blur": "Gaussian Blur", "vignette": "Vignette", "warm": "Warm", "cool": "Cool", "punchy": "Punchy Contrast"]

    /// A repeatable 0…1 number for frame step n (so a flicker is the same on every render).
    static func noise(_ n: Int, _ salt: Int = 0) -> Double {
        var x = UInt64(bitPattern: Int64(n &* 73856093 ^ salt &* 19349663)) &+ 0x9E3779B97F4A7C15
        x = (x ^ (x >> 30)) &* 0xBF58476D1CE4E5B9; x = (x ^ (x >> 27)) &* 0x94D049BB133111EB; x ^= x >> 31
        return Double(x % 10_000) / 10_000
    }

    public static func apply(_ img: CIImage, _ name: String, t: Double) -> CIImage {
        switch name {
        case "bw":
            return img.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0, kCIInputContrastKey: 1.15])
        case "sepia":
            return img.applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: 0.85])
        case "blur":
            return img.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: img.extent.height / 60]).cropped(to: img.extent)
        case "vignette":
            return img.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 1.0, kCIInputRadiusKey: max(img.extent.width, img.extent.height) / 1100])
        case "warm":
            return img.applyingFilter("CITemperatureAndTint", parameters: ["inputNeutral": CIVector(x: 6500, y: 0), "inputTargetNeutral": CIVector(x: 5200, y: 0)])
        case "cool":
            return img.applyingFilter("CITemperatureAndTint", parameters: ["inputNeutral": CIVector(x: 6500, y: 0), "inputTargetNeutral": CIVector(x: 8200, y: 0)])
        case "punchy":
            return img.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.15, kCIInputContrastKey: 1.18])
        case "flicker":
            // Old film: black and white, contrasty, brightness jumping about 12 times a second, now and then a dark frame.
            let n = Int(t * 12)
            let r = noise(n)
            let ev = r < 0.12 ? -0.9 : (r - 0.5) * 0.55
            var out = img.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0, kCIInputContrastKey: 1.3])
                .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
            let e = img.extent
            out = out.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.9, kCIInputRadiusKey: max(e.width, e.height) / 900])
            // A little grain.
            let grain = CIFilter(name: "CIRandomGenerator")!.outputImage!.transformed(by: CGAffineTransform(translationX: CGFloat(n * 37 % 500), y: CGFloat(n * 91 % 500)))
                .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0.08, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0.08, y: 0, z: 0, w: 0),
                                                              "inputBVector": CIVector(x: 0.08, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                                                              "inputBiasVector": CIVector(x: -0.04, y: -0.04, z: -0.04, w: 0)])
                .cropped(to: e)
            return grain.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: out]).cropped(to: e)
        default:
            return img
        }
    }

    /// The speaker shrunk from full frame (p = 0) into a rounded box on the right edge (p = 1), with a soft shadow.
    /// Effect Controls: scaled and turned about the frame's centre, moved, then faded; clipped to the frame.
    public static func move(_ img: CIImage, _ s: EffectControls.Sample, size: CGSize) -> CIImage {
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let k = max(0, s.scale) / 100
        let tf = CGAffineTransform(translationX: -c.x, y: -c.y)
            .concatenating(CGAffineTransform(scaleX: k, y: k))
            .concatenating(CGAffineTransform(rotationAngle: -s.rotation * .pi / 180))
            .concatenating(CGAffineTransform(translationX: c.x + s.x * size.width, y: c.y - s.y * size.height))
        var out = img.transformed(by: tf).cropped(to: CGRect(origin: .zero, size: size))
        let o = max(0, min(1, s.opacity / 100))
        if o < 0.9995 {
            out = out.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: CGFloat(o), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(o), z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(o), w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(o))])
        }
        return out
    }

    public static func pip(_ img: CIImage, size: CGSize, p: Double) -> CIImage {
        let W = size.width, H = size.height, k = CGFloat(p)
        let full = CGRect(origin: .zero, size: size)
        let boxH = H * 0.5, boxW = boxH * 0.8
        let box = CGRect(x: W * 0.955 - boxW, y: (H - boxH) / 2, width: boxW, height: boxH)
        let cropW = min(W, H * 0.8)
        let crop = CGRect(x: (W - cropW) / 2, y: 0, width: cropW, height: H)
        func lerp(_ a: CGRect, _ b: CGRect) -> CGRect {
            CGRect(x: a.minX + (b.minX - a.minX) * k, y: a.minY + (b.minY - a.minY) * k,
                   width: a.width + (b.width - a.width) * k, height: a.height + (b.height - a.height) * k)
        }
        let cr = lerp(full, crop), dr = lerp(full, box)
        var out = img.cropped(to: cr)
            .transformed(by: CGAffineTransform(translationX: -cr.minX, y: -cr.minY)
                .concatenating(CGAffineTransform(scaleX: dr.width / cr.width, y: dr.height / cr.height))
                .concatenating(CGAffineTransform(translationX: dr.minX, y: dr.minY)))
        guard k > 0.01 else { return out }
        let radius = H * 0.022 * k
        guard let mask = CIFilter(name: "CIRoundedRectangleGenerator", parameters: ["inputExtent": CIVector(cgRect: dr), "inputRadius": radius,
                                                                                    "inputColor": CIColor.white])?.outputImage else { return out }
        out = out.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: mask])
        let shadow = mask.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                                                                        "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.35 * k)])
            .transformed(by: CGAffineTransform(translationX: 0, y: -H * 0.012))
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: H * 0.02 * k])
        return out.composited(over: shadow)
    }

    /// The finished frame at time t, with any transition whose window covers t drawn on it.
    public static func transition(_ frame: CIImage, at t: Double, _ list: [(at: Double, kind: String, duration: Double)]) -> CIImage {
        var out = frame
        let e = frame.extent
        for x in list {
            let half = max(0.04, x.duration / 2), dt = t - x.at
            guard abs(dt) < half else { continue }
            let k = 1 - abs(dt) / half          // 0 at the edges, 1 at the moment itself
            switch x.kind {
            case "dip":
                let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: CGFloat(pow(k, 1.2)))).cropped(to: e)
                out = black.composited(over: out)
            case "flash":
                let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: CGFloat(pow(k, 1.5)))).cropped(to: e)
                out = white.composited(over: out)
            case "whip":
                // A fast pan: streaked sideways, the old shot leaving left, the new one arriving from the right.
                let blur = k * e.width * 0.06
                let shift = (dt < 0 ? -k : k) * e.width * 0.08   // leaving: moves left; arriving: settles in from the right
                out = out.clampedToExtent()
                    .applyingFilter("CIMotionBlur", parameters: [kCIInputRadiusKey: blur, kCIInputAngleKey: 0])
                    .transformed(by: CGAffineTransform(translationX: shift, y: 0))
                    .cropped(to: e)
            case "glitch":
                // Colour channels split and the picture jumps, a new pattern every 1/24 s.
                let n = Int(t * 24)
                let dx = (ClipEffect.noise(n, 1) - 0.5) * 2 * e.width * 0.03 * k
                let jump = (ClipEffect.noise(n, 2) - 0.5) * e.height * 0.04 * k
                let src = out.clampedToExtent().transformed(by: CGAffineTransform(translationX: 0, y: jump))
                let red = src.transformed(by: CGAffineTransform(translationX: dx, y: 0))
                    .applyingFilter("CIColorMatrix", parameters: ["inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0)])
                let rest = src.transformed(by: CGAffineTransform(translationX: -dx, y: 0))
                    .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0)])
                out = red.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: rest]).cropped(to: e)
                if ClipEffect.noise(n, 3) < 0.3 * k { out = out.applyingFilter("CIColorInvert") }
            default: break
            }
        }
        return out
    }
}

/// Subtitles drawn into the frame by the compositor: each cue rendered once as an image and laid on top.
public final class SubtitleBurn: @unchecked Sendable {
    let cues: [Captions.Cue]
    let style: Subtitles
    let size: CGSize
    var images: [Int: CIImage] = [:]
    let lock = NSLock()

    public init(cues: [Captions.Cue], style: Subtitles, renderSize: CGSize) {
        self.cues = cues.sorted { $0.start < $1.start }; self.style = style; self.size = renderSize
    }

    /// The cue on screen at t, positioned in the frame (Core Image coordinates, origin bottom left).
    func image(at t: Double) -> CIImage? {
        guard let i = cues.lastIndex(where: { $0.start <= t }), t < cues[i].end else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let img = images[i] { return img }
        let img = render(cues[i].text)
        images[i] = img
        return img
    }

    func render(_ text: String) -> CIImage? {
        let font = Subtitles.font(size.height, size: style.size)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.85)
        shadow.shadowBlurRadius = max(2, font.pointSize * 0.12) * 2
        shadow.shadowOffset = CGSize(width: 0, height: -max(1, font.pointSize * 0.04))
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let str = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white, .shadow: shadow, .paragraphStyle: para])
        let width = size.width * 0.8
        let box = str.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let pad = font.pointSize * 0.5
        let w = Int(width + pad * 2), h = Int(ceil(box.height) + pad * 2)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        str.draw(with: CGRect(x: pad, y: pad, width: width, height: ceil(box.height)), options: [.usesLineFragmentOrigin, .usesFontLeading])
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }
        // The text's bottom sits style.bottom of the frame height above the frame's bottom.
        return CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: (size.width - CGFloat(w)) / 2, y: size.height * style.bottom - pad))
    }
}

/// Draws each frame like AVFoundation's own compositor (layer transforms and opacity ramps, top layer first)
/// and grades the story footage on the way. Used only when the project has a grade.
public final class GradingCompositor: NSObject, AVVideoCompositing {
    static let context = CIContext(options: [.cacheIntermediates: false])

    public var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferMetalCompatibilityKey as String: true]
    }
    public var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferMetalCompatibilityKey as String: true]
    }
    public func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    public func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let out = request.renderContext.newPixelBuffer() else {
            request.finish(with: NSError(domain: "Grade", code: 1)); return
        }
        let size = request.renderContext.size
        let t = request.compositionTime
        var frame = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
        let raw = request.videoCompositionInstruction
        let lis = (raw as? GradedInstruction)?.layerInstructions ?? (raw as? AVVideoCompositionInstruction)?.layerInstructions
        if let lis {
            let ins = raw
            let graded = (ins as? GradedInstruction)?.graded ?? [:]
            let grade = (ins as? GradedInstruction)?.grade ?? ColorGrade()
            let effects = (ins as? GradedInstruction)?.effects ?? [:]
            let pipTracks = (ins as? GradedInstruction)?.pipTracks ?? []
            var pipped: [CIImage] = []
            // layerInstructions are top first; draw bottom up.
            for li in lis.reversed() {
                guard let px = request.sourceFrame(byTrackID: li.trackID) else { continue }
                var img = CIImage(cvPixelBuffer: px)
                let h = img.extent.height
                if let asset = graded[li.trackID] { img = grade.apply(img, asset: asset) }
                if let fx = effects[li.trackID] { img = ClipEffect.apply(img, fx, t: t.seconds) }
                // AVFoundation transforms work top-down; Core Image bottom-up.
                let tf = Self.transform(li, at: t)
                let flipIn = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
                let flipOut = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height)
                img = img.transformed(by: flipIn.concatenating(tf).concatenating(flipOut))
                let o = Self.opacity(li, at: t)
                if o < 0.999 {
                    img = img.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(o))])
                }
                if let m = (ins as? GradedInstruction)?.motions[li.trackID] {
                    img = ClipEffect.move(img, m.motion.at(t.seconds + m.offset), size: size)
                }
                if pipTracks.contains(li.trackID) { pipped.append(img); continue }
                frame = img.composited(over: frame)
            }
            if let g = ins as? GradedInstruction, !pipped.isEmpty {
                let ramp = 0.45, s = t.seconds
                let x = max(0, min(1, min(s - g.pipFrom, g.pipTo - s) / ramp))
                let p = x * x * (3 - 2 * x)
                for img in pipped { frame = ClipEffect.pip(img, size: size, p: p).composited(over: frame) }
            }
            if let list = (ins as? GradedInstruction)?.transitions, !list.isEmpty { frame = ClipEffect.transition(frame, at: t.seconds, list) }
            if let burn = (ins as? GradedInstruction)?.burn, let sub = burn.image(at: t.seconds) { frame = sub.composited(over: frame) }
        }
        Self.context.render(frame.cropped(to: CGRect(origin: .zero, size: size)), to: out, bounds: CGRect(origin: .zero, size: size),
                            colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        request.finish(withComposedVideoFrame: out)
    }

    static func transform(_ li: AVVideoCompositionLayerInstruction, at t: CMTime) -> CGAffineTransform {
        var a = CGAffineTransform.identity, b = CGAffineTransform.identity, r = CMTimeRange.zero
        guard li.getTransformRamp(for: t, start: &a, end: &b, timeRange: &r) else { return a }
        guard r.duration.seconds > 0, a != b else { return a }
        let k = CGFloat(max(0, min(1, (t - r.start).seconds / r.duration.seconds)))
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * k }
        return CGAffineTransform(a: mix(a.a, b.a), b: mix(a.b, b.b), c: mix(a.c, b.c), d: mix(a.d, b.d), tx: mix(a.tx, b.tx), ty: mix(a.ty, b.ty))
    }

    static func opacity(_ li: AVVideoCompositionLayerInstruction, at t: CMTime) -> Float {
        var a: Float = 1, b: Float = 1, r = CMTimeRange.zero
        guard li.getOpacityRamp(for: t, startOpacity: &a, endOpacity: &b, timeRange: &r) else { return a }
        guard r.duration.seconds > 0 else { return a }
        let k = Float(max(0, min(1, (t - r.start).seconds / r.duration.seconds)))
        return a + (b - a) * k
    }
}

// MARK: - Matching cameras

public enum CameraMatcher {
    /// Average colour of a camera's picture over a few frames, in linear light (0…1).
    public static func average(_ path: String, at times: [Double]) async -> (r: Double, g: Double, b: Double)? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path)))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 320, height: 320)
        var sum = (0.0, 0.0, 0.0), n = 0.0
        for t in times {
            guard let img = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image else { continue }
            let ci = CIImage(cgImage: img)
            let avg = ci.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: ci.extent)])
            var px = [UInt8](repeating: 0, count: 4)
            GradingCompositor.context.render(avg, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                             format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            // Linear light, where the compositor's gains apply.
            sum.0 += pow(Double(px[0]) / 255, 2.2); sum.1 += pow(Double(px[1]) / 255, 2.2); sum.2 += pow(Double(px[2]) / 255, 2.2); n += 1
        }
        guard n > 0 else { return nil }
        return (sum.0 / n, sum.1 / n, sum.2 / n)
    }

    /// Gains that bring every camera in the edit to the colour balance and brightness of the first one.
    public static func match(_ p: Project) async -> [String: ColorGrade.CameraMatch] {
        let ids = Array(NSOrderedSet(array: p.clips.map(\.videoAsset))) as? [String] ?? []
        guard ids.count > 1 else { return [:] }
        var avgs: [String: (r: Double, g: Double, b: Double)] = [:]
        for id in ids {
            guard let a = p.asset(id) else { continue }
            let times = p.clips.filter { $0.videoAsset == id }.prefix(6).map { $0.videoStart + $0.duration / 2 }
            avgs[id] = await average(a.path, at: times)
        }
        guard let ref = avgs[ids[0]] else { return [:] }
        // The average of a frame is part lighting, part what's in shot (a white wall, a dark set), so only half
        // the measured difference is corrected, and gently: gains within ±12%, exposure within ±0.5 stop.
        func gain(_ x: Double) -> Double { max(0.88, min(1.12, pow(x, 0.5))) }
        let lum = { (c: (r: Double, g: Double, b: Double)) in 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b }
        var out: [String: ColorGrade.CameraMatch] = [:]
        for id in ids.dropFirst() {
            guard let a = avgs[id], a.r > 0.001, a.g > 0.001, a.b > 0.001 else { continue }
            let k = lum(ref) / max(0.001, lum(a))
            out[id] = ColorGrade.CameraMatch(r: gain(ref.r / a.r / k), g: gain(ref.g / a.g / k), b: gain(ref.b / a.b / k),
                                             exposure: max(-0.5, min(0.5, log2(k) / 2)))
        }
        return out
    }
}
