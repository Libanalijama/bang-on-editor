import CutEngine
import SwiftUI

/// Premiere-style Effects panel: drag an effect onto a clip (V1) or B-roll shot (V2), or a transition onto a cut.
/// Double-click applies it to the selection (or the clip / cut at the playhead).
struct EffectsPanel: View {
    @ObservedObject var store: EditorStore
    @State private var search = ""

    static let transitions: [(String, String, String)] = [
        ("dissolve", "Cross Dissolve", "circle.lefthalf.filled"), ("dip", "Dip to Black", "circle.fill"),
        ("flash", "Dip to White", "sun.max.fill"), ("whip", "Whip Pan", "wind"), ("glitch", "Glitch", "waveform.path.ecg")]
    static let icons: [String: String] = ["bw": "circle.righthalf.filled", "flicker": "film", "sepia": "camera.filters", "blur": "drop",
                                          "vignette": "circle.dashed", "warm": "thermometer.sun", "cool": "snowflake", "punchy": "sparkles"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Search effects", text: $search).textFieldStyle(.roundedBorder).padding(8)
            List {
                Section("Video Effects") {
                    ForEach(ClipEffect.names.filter(matches), id: \.self) { n in
                        row(ClipEffect.labels[n] ?? n, icon: Self.icons[n] ?? "wand.and.stars", drag: "fx:" + n) { store.applyEffect(n) }
                    }
                    row("Remove Effect", icon: "xmark.circle", drag: "fx:none") { store.applyEffect(nil) }
                }
                Section("Video Transitions") {
                    ForEach(Self.transitions.filter { matches($0.1) }, id: \.0) { t in
                        row(t.1, icon: t.2, drag: "tr:" + t.0) { store.applyTransition(t.0) }
                    }
                }
            }
            .listStyle(.sidebar)
            Text(hint).font(.caption).foregroundStyle(.secondary).padding(8)
        }
    }

    var hint: String {
        if store.selectedOverlayID != nil { return "Double-click to apply to the selected B-roll, or drag onto any clip." }
        if store.selectedClipID != nil { return "Double-click to apply to the selected clip, or drag onto any clip." }
        return "Drag onto a clip or B-roll shot; transitions onto a cut. Double-click uses the clip or cut at the playhead."
    }

    func matches(_ s: String) -> Bool {
        search.isEmpty || (ClipEffect.labels[s] ?? s).localizedCaseInsensitiveContains(search) || s.localizedCaseInsensitiveContains(search)
    }

    func row(_ title: String, icon: String, drag: String, apply: @escaping () -> Void) -> some View {
        Label(title, systemImage: icon)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(count: 2, perform: apply)
            .draggable(drag) { Label(title, systemImage: icon).padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6)) }
            .contextMenu { Button("Apply", action: apply) }
    }
}
