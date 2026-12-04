import Foundation
import AVFoundation
import QuartzCore
import CoreText

// MARK: - Model

/// A graphic drawn over the edit: title, lower third, callout, stat or quote. Like B-roll it is pinned to a
/// moment of the main footage, so it moves with the edit. Everything about it stays editable.
public struct Graphic: Codable, Equatable, Identifiable {
    public enum Kind: String, Codable, CaseIterable {
        case title, lowerThird = "lower_third", callout, stat, quote
        public var label: String {
            switch self {
            case .title: return "Title"
            case .lowerThird: return "Lower third"
            case .callout: return "Callout"
            case .stat: return "Stat"
            case .quote: return "Quote"
            }
        }
        public var defaultPosition: Position {
            switch self {
            case .title, .stat, .quote: return .center
            case .lowerThird: return .bottomLeft
            case .callout: return .topRight
            }
        }
        public var defaultMotion: Motion {
            switch self {
            case .title: return .rise
            case .lowerThird: return .wipe
            case .callout, .stat: return .pop
            case .quote: return .fade
            }
        }
    }
    public enum Position: String, Codable, CaseIterable {
        case topLeft = "top_left", top, topRight = "top_right", left, center, right
        case bottomLeft = "bottom_left", bottom, bottomRight = "bottom_right"
    }
    public enum Motion: String, Codable, CaseIterable { case fade, rise, slide, pop, wipe }

    public var id: String
    public var kind: Kind
    public var text: String
    /// Second line: a role under a name, a label under a number, who said a quote.
    public var sub: String
    public var anchorAsset: String
    public var anchorSource: Double
    public var duration: Double
    public var position: Position?
    public var motion: Motion?
    /// Accent colour for this graphic only (#RRGGBB); otherwise the brand's.
    public var accent: String?

    public init(id: String = UUID().uuidString, kind: Kind, text: String, sub: String = "", anchorAsset: String,
                anchorSource: Double, duration: Double, position: Position? = nil, motion: Motion? = nil, accent: String? = nil) {
        self.id = id; self.kind = kind; self.text = text; self.sub = sub
        self.anchorAsset = anchorAsset; self.anchorSource = anchorSource; self.duration = duration
        self.position = position; self.motion = motion; self.accent = accent
    }
    public var place: Position { position ?? kind.defaultPosition }
    public var move: Motion { motion ?? kind.defaultMotion }
}

/// The house look every graphic starts from.
public struct Brand: Codable, Equatable {
    public var font = "Avenir Next"
    public var text = "#FFFFFF"
    public var accent = "#F5B700"
    public var panel = "#111111"
    public var panelOpacity = 0.72
    public init() {}
}

extension Project {
    /// Where each graphic sits on the timeline now (graphics whose moment was cut out are left off).
    public var placedGraphics: [(graphic: Graphic, start: Double)] {
        graphics.compactMap { g in timelineTime(asset: g.anchorAsset, source: g.anchorSource).map { (g, $0) } }
            .filter { $0.start < duration }
    }
}

// MARK: - Rendering

/// Builds the graphics as one Core Animation layer tree at the movie's size. The same tree plays over the
/// preview (in an AVSynchronizedLayer) and is burnt into the export (AVVideoCompositionCoreAnimationTool),
/// so what the editor sees is what renders.
public enum GraphicsRenderer {
    public static func layer(_ p: Project, size: CGSize) -> CALayer {
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: size)
        root.isGeometryFlipped = false
        let total = p.duration
        for (g, start) in p.placedGraphics {
            let dur = max(0.4, min(g.duration, total - start))
            root.addSublayer(make(g, brand: p.brand, size: size, start: start, duration: dur))
        }
        return root
    }

    static func make(_ g: Graphic, brand: Brand, size: CGSize, start: Double, duration: Double) -> CALayer {
        let W = size.width, H = size.height, u = H / 1080
        let accent = color(g.accent ?? brand.accent), ink = color(brand.text)
        let panel = color(brand.panel, alpha: brand.panelOpacity)
        let box = CALayer()            // the graphic, positioned on the frame
        var parts: [CALayer] = []
        var w: CGFloat = 0, h: CGFloat = 0
        var counter: (layer: CALayer, frames: [CGImage])?

        func img(_ s: String, _ pt: CGFloat, _ weight: CGFloat, _ c: CGColor, maxW: CGFloat, center: Bool = false, italic: Bool = false, shadow: Bool = false) -> (CGImage, CGSize)? {
            textImage(s, font: font(brand.font, size: pt * u, weight: weight, italic: italic), color: c, maxWidth: maxW, center: center, shadow: shadow ? 10 * u : 0)
        }
        func place(_ l: CALayer, _ r: CGRect) { l.frame = r; parts.append(l) }
        func image(_ i: (CGImage, CGSize), _ o: CGPoint) -> CALayer {
            let l = CALayer(); l.contents = i.0; l.frame = CGRect(origin: o, size: i.1); return l
        }

        switch g.kind {
        case .lowerThird:
            let pad = 30 * u, vpad = 18 * u, bar = 10 * u
            let name = img(g.text, 58, 0.62, ink, maxW: W * 0.6)
            let sub = g.sub.isEmpty ? nil : img(g.sub, 32, 0.23, ink.copy(alpha: 0.85)!, maxW: W * 0.6)
            let tw = max(name?.1.width ?? 0, sub?.1.width ?? 0)
            let th = (name?.1.height ?? 0) + (sub.map { $0.1.height + 4 * u } ?? 0)
            w = bar + tw + 2 * pad; h = th + 2 * vpad
            let bg = CALayer(); bg.backgroundColor = panel; place(bg, CGRect(x: bar, y: 0, width: w - bar, height: h))
            let ac = CALayer(); ac.backgroundColor = accent; place(ac, CGRect(x: 0, y: 0, width: bar, height: h))
            var y = h - vpad
            if let n = name { y -= n.1.height; parts.append(image(n, CGPoint(x: bar + pad, y: y))) }
            if let s = sub { y -= s.1.height + 4 * u; parts.append(image(s, CGPoint(x: bar + pad, y: y))) }
        case .title:
            let t = img(g.text, 124, 0.62, ink, maxW: W * 0.8, center: true, shadow: true)
            let s = g.sub.isEmpty ? nil : img(g.sub, 46, 0.23, ink, maxW: W * 0.7, center: true, shadow: true)
            w = max(t?.1.width ?? 0, s?.1.width ?? 0, 0.12 * W)
            let barH = 8 * u, gap = 26 * u
            h = (t?.1.height ?? 0) + gap + barH + (s.map { gap + $0.1.height } ?? 0)
            var y = h
            if let t { y -= t.1.height; parts.append(image(t, CGPoint(x: (w - t.1.width) / 2, y: y))) }
            y -= gap + barH
            let ac = CALayer(); ac.backgroundColor = accent; place(ac, CGRect(x: (w - 0.12 * W) / 2, y: y, width: 0.12 * W, height: barH))
            if let s { y -= gap + s.1.height; parts.append(image(s, CGPoint(x: (w - s.1.width) / 2, y: y))) }
        case .callout:
            let dark = color("#111111")
            let pad = 30 * u, vpad = 20 * u
            let t = img(g.text, 50, 0.62, dark, maxW: W * 0.4)
            let s = g.sub.isEmpty ? nil : img(g.sub, 30, 0.23, dark, maxW: W * 0.4)
            w = max(t?.1.width ?? 0, s?.1.width ?? 0) + 2 * pad
            h = (t?.1.height ?? 0) + (s.map { $0.1.height + 4 * u } ?? 0) + 2 * vpad
            let bg = CALayer(); bg.backgroundColor = accent; bg.cornerRadius = 16 * u; place(bg, CGRect(x: 0, y: 0, width: w, height: h))
            var y = h - vpad
            if let t { y -= t.1.height; parts.append(image(t, CGPoint(x: pad, y: y))) }
            if let s { y -= s.1.height + 4 * u; parts.append(image(s, CGPoint(x: pad, y: y))) }
        case .stat:
            // The number counts up to its value, keeping what's around it ("$", "%", "k").
            let frames = countFrames(g.text).compactMap { img($0, 170, 0.75, accent, maxW: W * 0.8, center: true, shadow: true) }
            let final = frames.last
            let s = g.sub.isEmpty ? nil : img(g.sub, 44, 0.4, ink, maxW: W * 0.6, center: true, shadow: true)
            let nw = frames.map(\.1.width).max() ?? 0, nh = final?.1.height ?? 0
            w = max(nw, s?.1.width ?? 0); h = nh + (s.map { 10 * u + $0.1.height } ?? 0)
            if let final {
                let n = CALayer(); n.contents = final.0
                n.contentsGravity = .center
                place(n, CGRect(x: (w - nw) / 2, y: h - nh, width: nw, height: nh))
                counter = (n, frames.map(\.0))
            }
            if let s { parts.append(image(s, CGPoint(x: (w - s.1.width) / 2, y: 0))) }
        case .quote:
            let scrim = CALayer(); scrim.backgroundColor = color("#000000", alpha: 0.55)
            let mark = img("\u{201C}", 200, 0.62, accent, maxW: W)
            let t = img(g.text, 64, 0.4, ink, maxW: W * 0.7, center: true, italic: true, shadow: true)
            let s = g.sub.isEmpty ? nil : img("— " + g.sub, 36, 0.23, ink.copy(alpha: 0.85)!, maxW: W * 0.7, center: true)
            w = max(t?.1.width ?? 0, s?.1.width ?? 0, 1)
            let mh = (mark?.1.height ?? 0) * 0.55
            h = mh + (t?.1.height ?? 0) + (s.map { 24 * u + $0.1.height } ?? 0)
            var y = h
            if let m = mark { parts.append(image(m, CGPoint(x: (w - m.1.width) / 2, y: h - m.1.height))); y -= mh }
            if let t { y -= t.1.height; parts.append(image(t, CGPoint(x: (w - t.1.width) / 2, y: y))) }
            if let s { y -= 24 * u + s.1.height; parts.append(image(s, CGPoint(x: (w - s.1.width) / 2, y: y))) }
            // The scrim covers the whole frame, so it sits behind the box, not in it.
            scrim.frame = CGRect(origin: .zero, size: size)
            box.addSublayer(scrim)
        }

        // Where on the frame (Core Animation's origin is bottom-left).
        let mx = 0.06 * W, my = 0.09 * H
        let pos = g.place
        let x: CGFloat = [.topLeft, .left, .bottomLeft].contains(pos) ? mx : [.topRight, .right, .bottomRight].contains(pos) ? W - mx - w : (W - w) / 2
        let y: CGFloat = [.bottomLeft, .bottom, .bottomRight].contains(pos) ? my : [.topLeft, .top, .topRight].contains(pos) ? H - my - h : (H - h) / 2
        let content = CALayer()
        content.frame = CGRect(x: x, y: y, width: w, height: h)
        parts.forEach(content.addSublayer)
        box.frame = CGRect(origin: .zero, size: size)
        box.addSublayer(content)

        // Timing: in, hold, out. Before and after, the box is invisible (its model opacity is 0).
        let begin = start <= 0 ? AVCoreAnimationBeginTimeAtZero : start
        let inT = min(0.5, duration * 0.3), outT = min(0.35, duration * 0.25)
        box.opacity = 0
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, NSNumber(value: min(0.3, inT) / duration), NSNumber(value: (duration - outT) / duration), 1]
        add(fade, to: box, begin: begin, duration: duration)

        let ease = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
        switch g.move {
        case .fade: break
        case .rise, .slide:
            let a = CABasicAnimation(keyPath: "position")
            var from = content.position
            if g.move == .rise { from.y -= 50 * u }
            else { from.x += [.topRight, .right, .bottomRight].contains(pos) ? 80 * u : -80 * u }
            a.fromValue = NSValue(point: from); a.toValue = NSValue(point: content.position)
            a.timingFunction = ease
            add(a, to: content, begin: begin, duration: inT)
        case .pop:
            let a = CAKeyframeAnimation(keyPath: "transform.scale")
            a.values = [0.6, 1.06, 1]; a.keyTimes = [0, 0.65, 1]
            a.timingFunctions = [ease, CAMediaTimingFunction(name: .easeInEaseOut)]
            add(a, to: content, begin: begin, duration: inT)
        case .wipe:
            let mask = CALayer()
            mask.backgroundColor = CGColor(gray: 0, alpha: 1)
            mask.anchorPoint = .zero
            mask.frame = CGRect(x: 0, y: 0, width: w, height: h)
            content.mask = mask
            let a = CABasicAnimation(keyPath: "bounds.size.width")
            a.fromValue = 0; a.toValue = w
            a.timingFunction = ease
            add(a, to: mask, begin: begin, duration: inT * 1.3)
        }
        if let (l, frames) = counter, frames.count > 1 {
            let a = CAKeyframeAnimation(keyPath: "contents")
            a.values = frames
            a.calculationMode = .discrete
            add(a, to: l, begin: begin + inT * 0.5, duration: min(1.2, max(0.4, duration * 0.4)))
        }
        return box
    }

    static func add(_ a: CAAnimation, to l: CALayer, begin: Double, duration: Double) {
        a.beginTime = begin
        a.duration = duration
        a.fillMode = .both
        a.isRemovedOnCompletion = false
        l.add(a, forKey: nil)
    }

    /// "73%" → "0%", "4%", … "73%"; "$1.2M" keeps its decimal; text with no number is one frame.
    static func countFrames(_ s: String) -> [String] {
        guard let r = s.range(of: #"\d[\d,]*(\.\d+)?"#, options: .regularExpression) else { return [s] }
        let raw = String(s[r]), digits = raw.replacingOccurrences(of: ",", with: "")
        guard let v = Double(digits) else { return [s] }
        let decimals = digits.split(separator: ".").dropFirst().first?.count ?? 0
        let grouped = raw.contains(",")
        let n = 24
        return (0...n).map { i in
            let t = Double(i) / Double(n), eased = 1 - pow(1 - t, 3)
            let x = i == n ? v : v * eased
            let f = NumberFormatter()
            f.numberStyle = .decimal; f.usesGroupingSeparator = grouped
            f.minimumFractionDigits = decimals; f.maximumFractionDigits = decimals
            return s.replacingCharacters(in: r, with: f.string(from: NSNumber(value: x)) ?? raw)
        }
    }

    // MARK: Drawing helpers (Core Text only, safe off the main thread)

    static func font(_ family: String, size: CGFloat, weight: CGFloat, italic: Bool) -> CTFont {
        var traits: [CFString: Any] = [kCTFontWeightTrait: weight]
        if italic { traits[kCTFontSymbolicTrait] = CTFontSymbolicTraits.traitItalic.rawValue }
        let d = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family, kCTFontTraitsAttribute: traits] as CFDictionary)
        let f = CTFontCreateWithFontDescriptor(d, size, nil)
        // Unknown family → the system's own bold.
        if (CTFontCopyFamilyName(f) as String).lowercased() != family.lowercased() {
            let sys = CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil) ?? f
            return sys
        }
        return f
    }

    static func textImage(_ s: String, font: CTFont, color: CGColor, maxWidth: CGFloat, center: Bool, shadow: CGFloat) -> (CGImage, CGSize)? {
        guard !s.isEmpty else { return nil }
        var align: CTTextAlignment = center ? .center : .left
        let para = withUnsafeBytes(of: &align) { p in
            [CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: p.baseAddress!)]
        }
        let style = CTParagraphStyleCreate(para, 1)
        let attr = NSAttributedString(string: s, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style,
        ])
        let setter = CTFramesetterCreateWithAttributedString(attr)
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil, CGSize(width: maxWidth, height: .greatestFiniteMagnitude), nil)
        let m = shadow * 1.5
        let size = CGSize(width: ceil(fit.width) + 2 * m + 2, height: ceil(fit.height) + 2 * m + 2)
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if shadow > 0 { ctx.setShadow(offset: CGSize(width: 0, height: -shadow * 0.3), blur: shadow, color: CGColor(gray: 0, alpha: 0.6)) }
        let path = CGPath(rect: CGRect(x: m + 1, y: m + 1, width: ceil(fit.width), height: ceil(fit.height)), transform: nil)
        CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), path, nil), ctx)
        return ctx.makeImage().map { ($0, size) }
    }

    public static func color(_ hex: String, alpha: Double = 1) -> CGColor {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return CGColor(gray: 1, alpha: alpha) }
        return CGColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: alpha)
    }
}
