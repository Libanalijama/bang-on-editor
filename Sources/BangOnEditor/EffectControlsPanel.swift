import AppKit
import CutEngine
import SwiftUI

/// Premiere's Effect Controls: Motion (Position, Scale, Rotation) and Opacity for the selected clip, each with a
/// stopwatch for keyframes, values you drag or type, and arrows to jump between keyframes.
struct EffectControlsPanel: View {
    @ObservedObject var store: EditorStore

    var body: some View {
        if let target = store.controlTarget, let p = store.project {
            let m = store.controls
            let size = p.graphicSize
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    header(target, p)
                    KeyStrip(store: store, motion: m, target: target)
                    section("Motion", reset: [.x, .y, .scale, .rotation]) {
                        row("Position", .x, m, extra: .y, format: "%.1f",
                            show: { $0 * size.width + size.width / 2 }, store: { ($0 - size.width / 2) / size.width },
                            showY: { $0 * size.height + size.height / 2 }, storeY: { ($0 - size.height / 2) / size.height }, step: 2)
                        row("Scale", .scale, m, format: "%.1f", step: 0.5, range: 0...1000)
                        row("Rotation", .rotation, m, format: "%.1f°", step: 0.5)
                    }
                    section("Opacity", reset: [.opacity]) {
                        row("Opacity", .opacity, m, format: "%.1f %%", step: 0.5, range: 0...100)
                    }
                    fxSection(target, p)
                    Text("Click a value to type it, or drag it left and right. The stopwatch starts keyframes at the playhead; after that every change makes or updates a keyframe there.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
            }
        } else {
            Text("Select a clip on the timeline to see its Effect Controls.")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder func header(_ t: ControlTarget, _ p: Project) -> some View {
        HStack {
            switch t {
            case .clip(let c, _):
                Text("\(t.title) · \(p.asset(c.videoAsset)?.fileName ?? "Clip")").font(.headline).lineLimit(1)
            case .overlay(let o, _):
                Text("\(t.title) · \(p.asset(o.assetId)?.fileName ?? "B-roll")").font(.headline).lineLimit(1)
                Spacer()
                Picker("Track", selection: Binding(get: { o.videoTrack }, set: { store.setTrack(o.id, $0) })) {
                    ForEach(2...5, id: \.self) { Text("V\($0)").tag($0) }
                }.labelsHidden().frame(width: 70).help("Video track: higher tracks are drawn on top")
            }
        }
    }

    @ViewBuilder func section<C: View>(_ title: String, reset: [EffectControls.Property], @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                Button { store.resetControls(reset) } label: { Image(systemName: "arrow.counterclockwise") }
                    .buttonStyle(.borderless).help("Reset \(title)")
            }
            content()
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
    }

    /// One property: stopwatch, name, value (or X and Y), keyframe arrows.
    func row(_ name: String, _ prop: EffectControls.Property, _ m: EffectControls, extra: EffectControls.Property? = nil, format: String,
             show: @escaping (Double) -> Double = { $0 }, store toStore: @escaping (Double) -> Double = { $0 },
             showY: @escaping (Double) -> Double = { $0 }, storeY: @escaping (Double) -> Double = { $0 },
             step: Double, range: ClosedRange<Double>? = nil) -> some View {
        let t = store.controlTime
        let animated = m[prop].animated
        return HStack(spacing: 6) {
            Button {
                store.editControls { mm, tt in
                    mm[prop].toggleAnimation(at: tt)
                    if let extra { mm[extra].toggleAnimation(at: tt) }
                }
            } label: { Image(systemName: "stopwatch").foregroundStyle(animated ? Color.accentColor : .secondary) }
                .buttonStyle(.borderless).help(animated ? "Stop keyframing (keeps the value here)" : "Keyframe this at the playhead")
            Text(name).frame(width: 64, alignment: .leading)
            ScrubField(value: show(m[prop].at(t)), step: step, format: format, range: range, store: store) { v in
                store.editControls(live: true) { mm, tt in mm[prop].set(toStore(v), at: tt) }
            }
            if let extra {
                ScrubField(value: showY(m[extra].at(t)), step: step, format: format, range: nil, store: store) { v in
                    store.editControls(live: true) { mm, tt in mm[extra].set(storeY(v), at: tt) }
                }
            }
            Spacer(minLength: 4)
            if animated {
                Button { store.goToKey(prop, next: false) } label: { Image(systemName: "chevron.left") }.buttonStyle(.borderless)
                    .help("Previous keyframe")
                Button {
                    store.editControls { mm, tt in
                        mm[prop].toggleKey(at: tt)
                        if let extra { mm[extra].toggleKey(at: tt) }
                    }
                } label: { Image(systemName: m[prop].hasKey(at: t) ? "diamond.fill" : "diamond").foregroundStyle(Color.accentColor) }
                    .buttonStyle(.borderless).help("Add or remove a keyframe at the playhead")
                Button { store.goToKey(prop, next: true) } label: { Image(systemName: "chevron.right") }.buttonStyle(.borderless)
                    .help("Next keyframe")
            }
        }
        .font(.system(size: 12))
    }

    @ViewBuilder func fxSection(_ t: ControlTarget, _ p: Project) -> some View {
        let fx: String? = { switch t { case .clip(let c, _): return p.effect(of: c); case .overlay(let o, _): return o.effect } }()
        if let fx {
            HStack {
                Text("fx").font(.caption.weight(.bold)).foregroundStyle(.yellow)
                Text(ClipEffect.labels[fx] ?? fx)
                Spacer()
                Button("Remove") { store.applyEffect(nil) }.controlSize(.small)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
        }
    }
}

/// A number you drag left and right to change, or click to type, like Premiere's blue values.
struct ScrubField: View {
    let value: Double
    let step: Double
    let format: String
    let range: ClosedRange<Double>?
    @ObservedObject var store: EditorStore
    let onChange: (Double) -> Void
    @State private var editing = false
    @State private var text = ""
    @State private var dragStart: Double?
    @FocusState private var focused: Bool

    func clamp(_ v: Double) -> Double { range.map { min($0.upperBound, max($0.lowerBound, v)) } ?? v }

    var body: some View {
        if editing {
            TextField("", text: $text)
                .textFieldStyle(.roundedBorder).frame(width: 72).focused($focused)
                .onAppear { focused = true }
                .onSubmit { commit() }
                .onChange(of: focused) { _, f in if !f { commit() } }
        } else {
            Text(String(format: format, value))
                .foregroundStyle(Color.accentColor)
                .monospacedDigit()
                .frame(minWidth: 56, alignment: .leading)
                .contentShape(Rectangle())
                .onHover { $0 ? NSCursor.resizeLeftRight.push() : NSCursor.pop() }
                .gesture(DragGesture(minimumDistance: 2)
                    .onChanged { g in
                        if dragStart == nil { dragStart = value; store.beginControlsEdit() }
                        let fine = NSEvent.modifierFlags.contains(.option) ? 0.1 : 1
                        onChange(clamp(dragStart! + Double(g.translation.width) * step * fine))
                    }
                    .onEnded { _ in dragStart = nil; store.endControlsEdit() })
                .onTapGesture { text = String(format: "%.2f", value); editing = true }
        }
    }

    func commit() {
        guard editing else { return }
        editing = false
        let cleaned = text.filter { "0123456789.-".contains($0) }
        guard let v = Double(cleaned) else { return }
        store.beginControlsEdit()
        onChange(clamp(v))
        store.endControlsEdit()
    }
}

/// The clip's length with its keyframes as diamonds and the playhead; click a diamond to go to it.
struct KeyStrip: View {
    @ObservedObject var store: EditorStore
    let motion: EffectControls
    let target: ControlTarget

    var body: some View {
        let sp = target.span
        GeometryReader { geo in
            let w = geo.size.width
            let x = { (src: Double) -> CGFloat in CGFloat((src - sp.srcIn) / max(0.01, sp.length)) * w }
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.08))
                ForEach(motion.keyTimes, id: \.self) { k in
                    Image(systemName: "diamond.fill").font(.system(size: 9)).foregroundStyle(Color.accentColor)
                        .position(x: x(k), y: 9)
                        .onTapGesture { if let tl = store.timelineTime(ofControlTime: k) { store.seek(tl) } }
                }
                Rectangle().fill(Color.red).frame(width: 1.5, height: 18).position(x: x(store.controlTime), y: 9)
            }
        }
        .frame(height: 18)
        .help("Keyframes on this clip; click one to go to it")
    }
}
