import Foundation

/// One keyframe of a property: `t` is the clip's own source time in seconds, so keys stay on the same picture
/// when the clip is trimmed or moved, as in Premiere.
public struct Keyframe: Codable, Equatable {
    public var t: Double
    public var v: Double
    public init(t: Double, v: Double) { self.t = t; self.v = v }
}

/// A property in Effect Controls: a fixed value, or keyframes (linear between them, held before the first and
/// after the last).
public struct MotionParam: Codable, Equatable {
    public var value: Double
    public var keys: [Keyframe]?
    public init(_ value: Double) { self.value = value }

    public var animated: Bool { !(keys ?? []).isEmpty }

    public func at(_ t: Double) -> Double {
        guard let k = keys, !k.isEmpty else { return value }
        let s = k.sorted { $0.t < $1.t }
        if t <= s[0].t { return s[0].v }
        if t >= s[s.count - 1].t { return s[s.count - 1].v }
        for i in 1..<s.count where t <= s[i].t {
            let a = s[i - 1], b = s[i]
            let f = b.t - a.t > 1e-9 ? (t - a.t) / (b.t - a.t) : 1
            return a.v + (b.v - a.v) * f
        }
        return s[s.count - 1].v
    }

    /// The value at time t: a keyframe there when the property is animated, else the fixed value.
    public mutating func set(_ v: Double, at t: Double) {
        guard var k = keys, !k.isEmpty else { value = v; return }
        if let i = k.firstIndex(where: { abs($0.t - t) < 1.0 / 120 }) { k[i].v = v } else { k.append(Keyframe(t: t, v: v)) }
        keys = k.sorted { $0.t < $1.t }
    }

    /// The stopwatch: on starts keyframing with a key at t holding the current value; off drops every key and
    /// keeps the value at t.
    public mutating func toggleAnimation(at t: Double) {
        if animated { value = at(t); keys = nil } else { keys = [Keyframe(t: t, v: value)] }
    }

    public func hasKey(at t: Double) -> Bool { (keys ?? []).contains { abs($0.t - t) < 1.0 / 120 } }

    /// Adds a key at t (holding the value there) or removes the one that is there.
    public mutating func toggleKey(at t: Double) {
        guard var k = keys else { return }
        if let i = k.firstIndex(where: { abs($0.t - t) < 1.0 / 120 }) {
            let v = k[i].v
            k.remove(at: i)
            if k.isEmpty { keys = nil; value = v } else { keys = k }
        } else { k.append(Keyframe(t: t, v: at(t))); keys = k.sorted { $0.t < $1.t } }
    }

    public func previousKey(before t: Double) -> Double? { (keys ?? []).map(\.t).filter { $0 < t - 1.0 / 120 }.max() }
    public func nextKey(after t: Double) -> Double? { (keys ?? []).map(\.t).filter { $0 > t + 1.0 / 120 }.min() }
}

/// Premiere's fixed effects on a clip: Motion (position, scale, rotation) and Opacity.
public struct EffectControls: Codable, Equatable {
    /// Position, as an offset of the picture's centre from the frame's centre: fractions of the frame's width and
    /// height (down is positive). The panel shows them as pixels, like Premiere.
    public var x = MotionParam(0)
    public var y = MotionParam(0)
    /// Percent.
    public var scale = MotionParam(100)
    /// Degrees, clockwise.
    public var rotation = MotionParam(0)
    /// Percent.
    public var opacity = MotionParam(100)
    public init() {}

    public var isIdentity: Bool { self == EffectControls() }

    public struct Sample: Equatable { public var x, y, scale, rotation, opacity: Double }
    public func at(_ t: Double) -> Sample {
        Sample(x: x.at(t), y: y.at(t), scale: scale.at(t), rotation: rotation.at(t), opacity: opacity.at(t))
    }

    public enum Property: String, CaseIterable { case x, y, scale, rotation, opacity }
    public subscript(p: Property) -> MotionParam {
        get { switch p { case .x: x; case .y: y; case .scale: scale; case .rotation: rotation; case .opacity: opacity } }
        set { switch p { case .x: x = newValue; case .y: y = newValue; case .scale: scale = newValue; case .rotation: rotation = newValue; case .opacity: opacity = newValue } }
    }
    /// Every keyframe time, for the panel's keyframe strip.
    public var keyTimes: [Double] { Array(Set(Property.allCases.flatMap { self[$0].keys?.map(\.t) ?? [] })).sorted() }
}

/// Motion on a story clip, anchored to a moment of its source (like ClipFX).
public struct ClipMotion: Codable, Equatable {
    public var asset: String
    public var source: Double
    public var motion: EffectControls
    public init(asset: String, source: Double, motion: EffectControls) { self.asset = asset; self.source = source; self.motion = motion }
}

extension Project {
    public func motion(of c: Clip) -> EffectControls? {
        clipMotion.last { $0.asset == c.assetId && $0.source >= c.srcIn - 1e-6 && $0.source < c.srcOut }?.motion
    }

    /// Replaces the clip's motion (identity removes it).
    public mutating func setMotion(_ m: EffectControls, for c: Clip) {
        clipMotion.removeAll { $0.asset == c.assetId && $0.source >= c.srcIn - 1e-6 && $0.source < c.srcOut }
        if !m.isIdentity { clipMotion.append(ClipMotion(asset: c.assetId, source: (c.srcIn + c.srcOut) / 2, motion: m)) }
    }
}
