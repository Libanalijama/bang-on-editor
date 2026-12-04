import CutEngine
import SwiftUI

struct SidePanel: View {
    @ObservedObject var store: EditorStore
    @State private var tab = 2

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("Ask").tag(2)
                Text("Cuts").tag(0)
                Text("Transcript").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)
            Divider()
            switch tab {
            case 0: RemovedList(store: store)
            case 1: TranscriptView(store: store)
            default: ChatView(store: store)
            }
        }
    }
}

/// Every part of the take the edit leaves out, with the reason. Click to jump there, Restore to bring it back.
struct RemovedList: View {
    @ObservedObject var store: EditorStore

    var body: some View {
        let removed = store.project?.removed ?? []
        let total = removed.reduce(0) { $0 + $1.span.duration }
        VStack(alignment: .leading, spacing: 0) {
            Text(String(format: "%d cuts · %.1fs removed", removed.count, total))
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 6)
            List {
                ForEach(removed) { r in
                    HStack(alignment: .top, spacing: 8) {
                        Circle().fill(color(r.reason)).frame(width: 8, height: 8).padding(.top, 5)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(r.reason.label).font(.system(size: 12, weight: .semibold))
                                Spacer()
                                Text(String(format: "%.2fs", r.span.duration)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                            }
                            if !r.note.isEmpty {
                                Text(r.note).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3)
                            }
                            HStack {
                                Text("Source \(formatTime(r.span.start))–\(formatTime(r.span.end))")
                                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                                Spacer()
                                Button("Restore") { store.restore(r) }.controlSize(.small)
                            }
                        }
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                    .onTapGesture { store.player.pause(); store.seek(store.editPoint(forRemoved: r)) }
                }
            }
            .listStyle(.inset)
        }
    }

    func color(_ r: CutReason) -> Color {
        switch r {
        case .silence: return .gray
        case .lead: return .secondary
        case .falseStart: return .orange
        case .repeatedTake: return .purple
        case .offScript: return .pink
        case .filler: return .yellow
        case .manual: return .blue
        }
    }
}

/// The transcript, word by word. Kept words are white, cut words are struck through.
/// Click a word to jump to it; shift-click to select a run; Delete removes it, or Restore brings it back.
struct TranscriptView: View {
    @ObservedObject var store: EditorStore

    var body: some View {
        let words = store.primaryAnalysis?.words ?? []
        VStack(alignment: .leading, spacing: 0) {
            if let sel = store.selectedWords {
                HStack {
                    Text("\(sel.count) word\(sel.count == 1 ? "" : "s") selected").font(.caption)
                    Spacer()
                    Button("Remove") { store.removeSelectedWords() }.controlSize(.small)
                    Button("Restore") { store.restoreSelectedWords() }.controlSize(.small)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                Divider()
            }
            ScrollView {
                FlowLayout(spacing: 3, lineSpacing: 5) {
                    ForEach(words.indices, id: \.self) { i in
                        WordChip(word: words[i], kept: store.isKept(words[i]),
                                 selected: store.selectedWords?.contains(i) ?? false,
                                 current: isCurrent(words[i]))
                            .onTapGesture { tap(i) }
                    }
                }
                .padding(10)
            }
        }
    }

    func isCurrent(_ w: Word) -> Bool {
        guard let tl = store.timelineTime(ofSource: (w.start + w.end) / 2) else { return false }
        let s = store.timelineTime(ofSource: w.start) ?? tl
        return store.currentTime >= s - 0.02 && store.currentTime < s + (w.end - w.start)
    }

    func tap(_ i: Int) {
        let words = store.primaryAnalysis?.words ?? []
        if NSEvent.modifierFlags.contains(.shift), let sel = store.selectedWords {
            store.selectedWords = min(sel.lowerBound, i)...max(sel.upperBound, i)
        } else {
            store.selectedWords = i...i
            store.selectedClipID = nil
            if let t = store.timelineTime(ofSource: words[i].start + 0.001) { store.player.pause(); store.seek(t) }
        }
    }
}

struct WordChip: View {
    let word: Word
    let kept: Bool
    let selected: Bool
    let current: Bool

    var body: some View {
        Text(word.text)
            .font(.system(size: 13))
            .strikethrough(!kept, color: .secondary)
            .foregroundStyle(kept ? Color.primary : Color.secondary.opacity(0.6))
            .padding(.horizontal, 2)
            .background(RoundedRectangle(cornerRadius: 3).fill(
                selected ? Color.accentColor.opacity(0.45) : current ? Color.yellow.opacity(0.35) : Color.clear))
    }
}

/// Lays children out left to right, wrapping like text.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 300
        var x: CGFloat = 0, y: CGFloat = 0, lineH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > width && x > 0 { x = 0; y += lineH + lineSpacing; lineH = 0 }
            x += sz.width + spacing
            lineH = max(lineH, sz.height)
        }
        return CGSize(width: width, height: y + lineH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX && x > bounds.minX { x = bounds.minX; y += lineH + lineSpacing; lineH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            lineH = max(lineH, sz.height)
        }
    }
}
