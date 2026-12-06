import AppKit
import AVFoundation
import QuartzCore

/// Plain subtitles: white text with a soft shadow, centred in one fixed place, no animation. Drawn by the
/// editor itself (no designer), so they appear instantly and cost nothing. The preview draws the same cues
/// with the same font, size and position.
public struct Subtitles: Codable, Equatable {
    /// Text height as a share of the frame height (0.045 ≈ 49 px on 1080p).
    public var size = 0.045
    /// Distance of the last line's bottom from the bottom of the frame, as a share of its height.
    public var bottom = 0.08
    /// Most characters per cue.
    public var maxChars = 42
    /// ALL-CAPS text (bolder, the YouTube-channel look).
    public var caps = false
    public init() {}

    public enum CodingKeys: String, CodingKey { case size, bottom, maxChars, caps }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        size = try c.decodeIfPresent(Double.self, forKey: .size) ?? 0.045
        bottom = try c.decodeIfPresent(Double.self, forKey: .bottom) ?? 0.08
        maxChars = try c.decodeIfPresent(Int.self, forKey: .maxChars) ?? 42
        caps = try c.decodeIfPresent(Bool.self, forKey: .caps) ?? false
    }

    /// The font used in export and preview, for a frame `height` pixels tall.
    public static func font(_ height: CGFloat, size: Double) -> NSFont {
        NSFont.systemFont(ofSize: max(10, height * CGFloat(size)), weight: .semibold)
    }

    /// One layer holding every cue, for AVVideoCompositionCoreAnimationTool (origin bottom left, pixels).
    public static func layer(_ cues: [Captions.Cue], style: Subtitles, renderSize: CGSize) -> CALayer {
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: renderSize)
        let font = font(renderSize.height, size: style.size)
        let width = renderSize.width * 0.8
        for cue in cues where cue.end > cue.start {
            let text = NSAttributedString(string: cue.text, attributes: [.font: font, .foregroundColor: NSColor.white])
            let box = text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading])
            let l = CATextLayer()
            l.string = text
            l.isWrapped = true
            l.alignmentMode = .center
            l.contentsScale = 1
            l.frame = CGRect(x: (renderSize.width - width) / 2, y: renderSize.height * style.bottom,
                             width: width, height: ceil(box.height) + 4)
            l.shadowColor = NSColor.black.cgColor
            l.shadowOpacity = 0.85
            l.shadowRadius = max(2, font.pointSize * 0.12)
            l.shadowOffset = CGSize(width: 0, height: -max(1, font.pointSize * 0.04))
            l.opacity = 0
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1; a.toValue = 1
            a.beginTime = cue.start <= 0 ? AVCoreAnimationBeginTimeAtZero : cue.start
            a.duration = cue.end - cue.start
            a.isRemovedOnCompletion = false
            a.fillMode = .removed
            l.add(a, forKey: "show")
            root.addSublayer(l)
        }
        return root
    }
}

extension Captions {
    /// The cues for plain subtitles: the edit's words with the project's spelling fixes.
    public static func subtitleCues(_ p: Project, _ an: [String: MediaAnalysis]) -> [Cue] {
        let style = p.subtitles ?? Subtitles()
        // A full-screen graphic hides the picture: the subtitles step aside while it is up (trimmed around it).
        let cards = p.placedGraphics.filter { $0.graphic.fullFrame == true && $0.graphic.movie != nil }.map { ($0.start, $0.start + $0.graphic.duration) }
        let shown: [Cue] = cues(p, an, maxChars: style.maxChars).compactMap { c0 in
            var c = c0
            for (a, b) in cards where c.start < b && c.end > a {
                if c.start >= a && c.end <= b { return nil }
                if c.start < a { c.end = min(c.end, a) } else { c.start = max(c.start, b) }
            }
            return c.end - c.start >= 0.3 ? c : nil
        }
        return shown.map { c in
            let text = c.text.split(separator: " ").map { p.fixWord(String($0)) }.joined(separator: " ")
            return Cue(start: c.start, end: c.end, text: style.caps ? text.uppercased() : text)
        }
    }
}

extension Project {
    /// The word with the editor's spelling correction applied (punctuation around it kept).
    public func fixWord(_ word: String) -> String {
        guard !wordFixes.isEmpty else { return word }
        let core = word.trimmingCharacters(in: .punctuationCharacters)
        guard !core.isEmpty, let to = wordFixes.first(where: { $0.key.caseInsensitiveCompare(core) == .orderedSame })?.value else { return word }
        return word.replacingOccurrences(of: core, with: to)
    }
}
