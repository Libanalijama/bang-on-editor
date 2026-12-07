import CutEngine
import SwiftUI

struct SidePanel: View {
    @ObservedObject var store: EditorStore
    @State private var tab = 2

    var body: some View {
        VStack(spacing: 0) {
            if store.selectedGraphic != nil {
                GraphicInspector(store: store)
                Divider()
            } else if store.selectedSound != nil {
                SoundInspector(store: store)
                Divider()
            }
            Picker("", selection: $tab) {
                Text("Ask").tag(2)
                Text("Clips").tag(3)
                Text("Effects").tag(4)
                Text("Controls").tag(5)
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
            case 3: ClipsView(store: store)
            case 4: EffectsPanel(store: store)
            case 5: EffectControlsPanel(store: store)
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
                                Text("\(clipName(r.assetId))\(formatTime(r.span.start))–\(formatTime(r.span.end))")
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

    func clipName(_ id: String) -> String {
        guard let p = store.project, p.media.count > 1, let i = p.media.firstIndex(where: { $0.id == id }) else { return "Source " }
        return "Clip \(i + 1) · "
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
        case .otherTake: return .teal
        }
    }
}

/// The transcript, word by word, clip after clip in story order. Kept words are white, cut words are struck
/// through. Click a word to jump to it; shift-click to select a run; Delete removes it, or Restore brings it back.
struct TranscriptView: View {
    @ObservedObject var store: EditorStore

    var body: some View {
        let sw = store.story
        let p = store.project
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
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(p?.storyOrder ?? [], id: \.id) { m in
                        if let base = sw.start[m.id], let n = store.analyses[m.id]?.words.count {
                            if (p?.storyOrder.count ?? 0) > 1 {
                                Text(m.fileName).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            }
                            FlowLayout(spacing: 3, lineSpacing: 5) {
                                ForEach(base..<(base + n), id: \.self) { i in
                                    WordChip(word: sw.entries[i].word, kept: store.isKept(sw.entries[i]),
                                             selected: store.selectedWords?.contains(i) ?? false,
                                             current: isCurrent(sw.entries[i]))
                                        .onTapGesture { tap(i, sw) }
                                }
                            }
                        }
                    }
                }
                .padding(10)
            }
        }
    }

    func isCurrent(_ e: StoryWords.Entry) -> Bool {
        guard let s = store.timelineTime(asset: e.assetId, source: e.word.start + 0.001) else { return false }
        return store.currentTime >= s - 0.02 && store.currentTime < s + (e.word.end - e.word.start)
    }

    func tap(_ i: Int, _ sw: StoryWords) {
        if NSEvent.modifierFlags.contains(.shift), let sel = store.selectedWords {
            store.selectedWords = min(sel.lowerBound, i)...max(sel.upperBound, i)
        } else {
            store.selectedWords = i...i
            store.selectedClipID = nil
            let e = sw.entries[i]
            if let t = store.timelineTime(asset: e.assetId, source: e.word.start + 0.001) { store.player.pause(); store.seek(t) }
        }
    }
}

/// The clips of the project in story order, and every line that was said in more than one take.
struct ClipsView: View {
    @ObservedObject var store: EditorStore

    var body: some View {
        let p = store.project
        let media = p?.media ?? []
        let order = (p?.storyOrder ?? []) + media.filter { m in p?.excluded.contains(m.id) ?? false }
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("\(media.count) clip\(media.count == 1 ? "" : "s"), in story order").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button { store.chooseAdd() } label: { Label("Add Clips", systemImage: "plus") }.controlSize(.small)
                }
                ForEach(Array(order.enumerated()), id: \.element.id) { k, m in
                    clipRow(m, number: (media.firstIndex { $0.id == m.id } ?? 0) + 1, position: k, count: order.count,
                            out: p?.excluded.contains(m.id) ?? false)
                }
                ForEach(p?.multicam ?? []) { g in
                    Divider().padding(.vertical, 4)
                    multicamSection(g)
                }
                Divider().padding(.vertical, 4)
                takesSection
            }
            .padding(10)
        }
    }

    func multicamSection(_ g: MulticamGroup) -> some View {
        let here = store.shotHere
        let onScreen = here?.group.id == g.id ? here?.clip.videoAsset : nil
        let picked = here.map { h in g.overrides.contains { $0.span.contains((h.clip.srcIn + h.clip.srcOut) / 2) } } ?? false
        let media = store.project?.media ?? []
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Multicam · \(g.angles.count) cameras synced by sound").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Sync again") { store.resyncCameras() }.controlSize(.small).disabled(store.busy)
            }
            ForEach(Array(g.angles.enumerated()), id: \.element.assetId) { k, a in
                let m = media.first { $0.id == a.assetId }
                HStack(spacing: 6) {
                    Text("\(k + 1)").font(.system(size: 11, weight: .bold)).frame(width: 18, height: 18)
                        .background(Circle().fill(onScreen == a.assetId ? Color.orange.opacity(0.8) : Color.accentColor.opacity(0.35)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(m?.fileName ?? a.assetId).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        Text([a.assetId == g.audio ? "sound + transcript" : String(format: "%+.2fs from the sound camera", -a.offset),
                              g.people[a.assetId].map { "\($0) \($0 == 1 ? "person" : "people") in shot" },
                              a.assetId == g.audio ? nil : String(format: "match %.0f%%", a.score * 100)].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if a.assetId != g.audio {
                        Button("Use for sound") { store.useForSound(a.assetId, in: g.id) }.controlSize(.small).disabled(store.busy)
                            .help("Take the sound and transcript from this camera instead; your edits carry over")
                    }
                    Button("Show here") { store.switchAngle(k + 1) }.controlSize(.small)
                        .disabled(here?.group.id != g.id || onScreen == a.assetId)
                        .help("Use this camera for the shot under the playhead (key \(k + 1))")
                }
            }
            HStack {
                Text(here?.group.id == g.id ? (picked ? "This shot: your pick" : "This shot: automatic (whoever is speaking)") : "Playhead isn't on this multicam")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Automatic here") { store.automaticAngleHere() }.controlSize(.small).disabled(!picked)
            }
            Text("Keys 1–\(g.angles.count) switch the shot under the playhead, 0 hands it back. Or ask: “stay on the wide here”.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    func clipRow(_ m: MediaAsset, number: Int, position: Int, count: Int, out: Bool) -> some View {
        let kept = store.clips.filter { $0.assetId == m.id }.reduce(0) { $0 + $1.duration }
        let firstLine = store.analyses[m.id]?.words.prefix(9).map(\.text).joined(separator: " ") ?? "Analysing…"
        let problem = MediaCheck.why(m, against: store.primaryAsset)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("\(number)").font(.system(size: 11, weight: .bold)).frame(width: 18, height: 18)
                    .background(Circle().fill(out ? Color.gray.opacity(0.3) : Color.accentColor.opacity(0.6)))
                Text(m.fileName).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button { store.moveClip(m.id, by: -1) } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(.borderless).disabled(out || position == 0).help("Earlier in the story")
                Button { store.moveClip(m.id, by: 1) } label: { Image(systemName: "chevron.down") }
                    .buttonStyle(.borderless).disabled(out || position >= count - 1).help("Later in the story")
            }
            Text(out ? "Left out\(problem.map { " — " + $0 } ?? "")"
                     : String(format: "%@ of %@ used · TC %@", formatTime(kept), formatTime(m.duration), m.startTimecode ?? "none"))
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(out ? Color.orange : Color.secondary)
            Text("“\(firstLine)…”").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            HStack {
                if !out {
                    Button("Go to") {
                        if let c = store.clips.firstIndex(where: { $0.assetId == m.id }) {
                            store.player.pause(); store.seek(store.clips[..<c].reduce(0) { $0 + $1.duration })
                        }
                    }.controlSize(.small)
                }
                Button(out ? "Put back in" : "Leave out") { store.setExcluded(m.id, !out) }.controlSize(.small)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(out ? 0.05 : 0.1)))
    }

    @ViewBuilder
    var takesSection: some View {
        let groups = store.project?.takeGroups ?? []
        let media = store.project?.media ?? []
        HStack {
            Text(groups.isEmpty ? "No line was said in more than one clip." : "Lines with more than one take (\(groups.count))")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            if media.count > 1 { Button("Match again") { store.rematchTakes() }.controlSize(.small).help("Your own picks are kept") }
        }
        ForEach(groups) { g in
            VStack(alignment: .leading, spacing: 4) {
                Text("“\(g.text)”").font(.system(size: 12)).lineLimit(3)
                Text(g.reason).font(.system(size: 10)).foregroundStyle(g.pinned ? Color.accentColor : Color.secondary)
                ForEach(Array(g.takes.enumerated()), id: \.offset) { k, t in
                    let clip = (media.firstIndex { $0.id == t.assetId } ?? 0) + 1
                    let words = store.analyses[t.assetId]?.words ?? []
                    let text = t.to < words.count ? words[t.from...t.to].map(\.text).joined(separator: " ") : ""
                    Button { store.useTake(group: g.id, take: k) } label: {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: k == g.chosen ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(k == g.chosen ? Color.accentColor : Color.secondary)
                            Text("Take \(k + 1) · clip \(clip): \(text)").font(.system(size: 11)).lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(k == g.chosen)
                    .help(k == g.chosen ? "In use" : "Use this take")
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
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

/// The selected graphic: what it is, how it's going, and asking for changes.
struct GraphicInspector: View {
    @ObservedObject var store: EditorStore
    @State private var change = ""
    /// The length you set with the stepper; nil shows the graphic's own length.
    @State private var edited: Double?

    var body: some View {
        if let g = store.selectedGraphic {
            let step = store.graphicSteps[g.id]
            let seconds = edited ?? g.duration
            let len = Binding(get: { edited ?? g.duration }, set: { edited = abs($0 - g.duration) > 0.05 ? $0 : nil })
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(g.label).font(.headline).lineLimit(1)
                    Spacer()
                    Button { store.selectedGraphicID = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).help("Done")
                }
                if let step {
                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text(step + "…").foregroundStyle(.secondary) }
                } else if g.status == .failed {
                    Text(g.message ?? "It failed.").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    Button("Try Again") { store.retryGraphic(g.id) }
                } else if g.status != .ready {
                    Text("Stopped before it finished.").foregroundStyle(.secondary)
                    Button("Carry On") { store.retryGraphic(g.id) }
                } else if let m = g.message {
                    Text(m).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if step == nil && store.staleGraphics.contains(g.id) {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                        Text("The words under it changed since it was designed.").font(.caption)
                        Button("Update to the Edit") { store.updateGraphicToEdit(g.id) }
                    }
                }
                if step == nil, g.status == .ready || g.needsRender == true {
                    InstantEdits(store: store, g: g)
                }
                DisclosureGroup("Brief") {
                    ScrollView { Text(([g.brief] + g.revisions.map { "Then: " + $0 }).joined(separator: "\n\n")).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 120)
                }
                HStack {
                    TextField("Change it… (e.g. bigger, red, slower in)", text: $change, axis: .vertical).lineLimit(1...4)
                        .onSubmit(send)
                    Button("Send", action: send).disabled(change.trimmingCharacters(in: .whitespaces).isEmpty || step != nil)
                }
                HStack {
                    Stepper(String(format: "Length %.1f s", seconds), value: len, in: 0.5...(g.captions ? 3600 : 60), step: 0.5)
                    if abs(seconds - g.duration) > 0.05 {
                        Button("Retime") { store.reviseSelectedGraphic("", seconds: seconds) }.disabled(step != nil)
                    }
                    Spacer()
                    let versions = store.projectDir.map { GraphicStudio.versions($0, g.id) } ?? []
                    if versions.count > 1 {
                        Picker("", selection: Binding(get: { g.version }, set: { store.useGraphicVersion($0) })) {
                            ForEach(versions, id: \.self) { Text("v\($0)").tag($0) }
                        }.labelsHidden().frame(width: 64).help("Switch between the versions made so far")
                    }
                    Button { store.revealGraphicFiles() } label: { Image(systemName: "folder") }
                        .buttonStyle(.borderless).help("Show the graphic's HyperFrames files")
                }
            }
            .controlSize(.small)
            .padding(10)
            .onChange(of: g.id) { _, _ in edited = nil; change = "" }
            .onChange(of: g.duration) { _, _ in edited = nil }
        }
    }

    func send() {
        let c = change.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return }
        store.reviseSelectedGraphic(c, seconds: edited)
        change = ""
    }
}

/// Describe a graphic in your own words; the designer builds it at the playhead.
struct NewGraphicSheet: View {
    @ObservedObject var store: EditorStore
    @Environment(\.dismiss) private var dismiss
    @State private var brief = ""
    @State private var seconds = 4.0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("New graphic at \(formatTime(store.currentTime))").font(.headline)
            Text("Describe it like you'd brief a motion designer: what it says, the look, how it moves, where it sits. Any style — MrBeast pop-ups, Nico-style captions, animated charts, a full-screen title card.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $brief).font(.body).frame(minHeight: 120).border(Color.secondary.opacity(0.3))
            HStack {
                Stepper(String(format: "Length %.1f s", seconds), value: $seconds, in: 0.5...60, step: 0.5)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Design It") { store.newGraphic(brief: brief, seconds: seconds); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}

/// Level, ducking and fades for the selected music or effect.
struct SoundInspector: View {
    @ObservedObject var store: EditorStore

    var body: some View {
        if let s = store.selectedSound {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text((s.kind == .music ? "♪ " : "◆ ") + s.name).font(.headline).lineLimit(1)
                    Spacer()
                    Button { store.selectedSoundID = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).help("Done")
                }
                Stepper(String(format: "Level %+.0f dB", s.gainDb), value: Binding(get: { s.gainDb }, set: { store.setSoundLevel(s.id, gain: $0) }), in: -40...12, step: 1)
                Stepper(s.duckDb > 0 ? String(format: "Dips %.0f dB under speech", s.duckDb) : "No dip under speech",
                        value: Binding(get: { s.duckDb }, set: { store.setSoundLevel(s.id, duck: $0) }), in: 0...40, step: 2)
                HStack {
                    Text(String(format: "%.1f s", s.duration)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Remove") { store.removeSelectedSound() }
                }
            }
            .controlSize(.small)
            .padding(10)
        }
    }
}

/// Designed captions for the whole edit, in whatever style the editor describes.
struct CaptionsSheet: View {
    @ObservedObject var store: EditorStore
    @Environment(\.dismiss) private var dismiss
    @State private var brief = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Subtitles").font(.headline)
            Text("Plain subtitles: white text with a soft shadow, centred low in one place, no animation. They appear at once and can be corrected word by word (right-click a word in the transcript, or ask: “Raphae is spelled Raphael”).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Plain Subtitles") { store.setSubtitles(true); dismiss() }.keyboardShortcut(.defaultAction)
            }
            Divider()
            DisclosureGroup("Designed, animated captions instead") {
                Text("Describe a style and the motion designer builds it (takes minutes). Only if you want styled captions.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $brief).font(.body).frame(minHeight: 80).border(Color.secondary.opacity(0.3))
                HStack { Spacer(); Button("Design Captions") { store.addCaptions(brief: brief); dismiss() }.disabled(brief.trimmingCharacters(in: .whitespaces).isEmpty) }
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}

/// Every saved version of the project (one every couple of minutes, and before every big change).
struct VersionsSheet: View {
    @ObservedObject var store: EditorStore
    @Environment(\.dismiss) private var dismiss
    @State private var picked: String?

    var body: some View {
        let list = store.versions
        VStack(alignment: .leading, spacing: 10) {
            Text("Project versions").font(.headline)
            Text("Saved automatically every couple of minutes and before every Ask edit, import and restore. Going back is undoable.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if list.isEmpty {
                Text("No versions yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 80)
            } else {
                List(list, selection: $picked) { v in
                    Text(v.date.formatted(date: .abbreviated, time: .standard)).tag(v.path)
                }.frame(minHeight: 220)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Go Back to This Version") {
                    if let v = list.first(where: { $0.path == picked }) { store.restoreVersion(v) }
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(picked == nil)
            }
        }
        .padding(16)
        .frame(width: 420)
    }
}


/// Changes that show at once, without the designer: the words it shows, its colours, where it sits and how big.
struct InstantEdits: View {
    @ObservedObject var store: EditorStore
    let g: Graphic
    @State private var texts: [String] = []
    @State private var edited: [String: String] = [:]
    @State private var colors: [String] = []
    @State private var pending: DispatchWorkItem?

    var body: some View {
        DisclosureGroup("Quick changes (instant)") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(texts, id: \.self) { t in
                    TextField("", text: Binding(get: { edited[t] ?? t }, set: { v in
                        edited[t] = v
                        // Applied a moment after typing stops, as well as on Return.
                        pending?.cancel()
                        let w = DispatchWorkItem { commit(t) }
                        pending = w
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w)
                    }))
                        .onSubmit { pending?.cancel(); commit(t) }
                }
                if !colors.isEmpty {
                    HStack {
                        Text("Colours").foregroundStyle(.secondary)
                        ForEach(colors.prefix(6), id: \.self) { c in
                            ColorPicker("", selection: Binding(get: { Color(hex: c) }, set: { new in
                                if let h = new.hex, h != c { store.replaceInGraphic(g.id, c, h); reload() }
                            }), supportsOpacity: false).labelsHidden()
                        }
                    }
                }
                let n = g.nudge ?? Graphic.Nudge()
                HStack {
                    Text("Size").foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                    Slider(value: Binding(get: { n.scale }, set: { store.nudgeGraphic(g.id, scale: $0) }), in: 0.5...1.6)
                }
                HStack {
                    Text("Across").foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                    Slider(value: Binding(get: { n.x }, set: { store.nudgeGraphic(g.id, x: $0) }), in: -0.4...0.4)
                }
                HStack {
                    Text("Up/down").foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                    Slider(value: Binding(get: { n.y }, set: { store.nudgeGraphic(g.id, y: $0) }), in: -0.4...0.4)
                }
                if g.needsRender == true { Text("Changed by hand: rendered again when you export.").font(.caption).foregroundStyle(.secondary) }
                if !store.liveGraphicIDs.contains(g.id) {
                    Text("Text and colour changes show once it's rendered (live preview needs the HyperFrames runtime).").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: g.id) { _, _ in reload() }
    }

    func reload() { texts = store.graphicTexts(g.id); colors = store.graphicColors(g.id); edited = [:] }
    func commit(_ t: String) {
        guard let new = edited[t], new != t, !new.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        store.replaceInGraphic(g.id, t, new)
        reload()
    }
}

/// The colour grade of the story footage: looks, sliders, a LUT and camera matching. Changes show live.
struct ColorSheet: View {
    @ObservedObject var store: EditorStore
    @Environment(\.dismiss) private var dismiss
    @State private var started = false

    var body: some View {
        let g = store.project?.grade ?? ColorGrade()
        VStack(alignment: .leading, spacing: 10) {
            Text("Colour").font(.headline)
            HStack {
                ForEach(["natural", "warm", "cool", "cinematic", "punchy", "moody", "bw", "none"], id: \.self) { l in
                    Button(l == "bw" ? "B&W" : l.capitalized) { store.applyLook(l) }
                }
            }.controlSize(.small)
            slider("Exposure", g.exposure, -1.5...1.5) { var x = g; x.exposure = $0; return x }
            slider("Contrast", g.contrast, 0.7...1.4) { var x = g; x.contrast = $0; return x }
            slider("Saturation", g.saturation, 0...1.8) { var x = g; x.saturation = $0; return x }
            slider("Warmth", g.warmth, -2.5...2.5) { var x = g; x.warmth = $0; return x }
            slider("Tint", g.tint, -2...2) { var x = g; x.tint = $0; return x }
            slider("Vignette", g.vignette, 0...1) { var x = g; x.vignette = $0; return x }
            HStack {
                Button("LUT…") { store.chooseLUT() }
                if let lut = g.lut {
                    Text((lut as NSString).lastPathComponent).lineLimit(1).foregroundStyle(.secondary)
                    slider("Amount", g.lutAmount, 0...1) { var x = g; x.lutAmount = $0; return x }
                    Button("Remove") { var x = g; x.lut = nil; store.setGrade(x, undo: true) }
                }
            }
            HStack {
                Button("Match Cameras") { store.matchCameras() }
                    .help("Brings every camera angle to the first one's colour and brightness")
                if !g.cameras.isEmpty {
                    Text("\(g.cameras.count + 1) cameras matched").foregroundStyle(.secondary)
                    Button("Undo Match") { var x = g; x.cameras = [:]; store.setGrade(x, undo: true) }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Text("Graded: the main footage. B-roll, graphics and subtitles keep their own colours.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 560)
    }

    func slider(_ name: String, _ value: Double, _ range: ClosedRange<Double>, _ make: @escaping (Double) -> ColorGrade) -> some View {
        HStack {
            Text(name).frame(width: 72, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { store.setGrade(make($0), undo: !started); started = true }), in: range)
            Text(String(format: "%.2f", value)).monospacedDigit().foregroundStyle(.secondary).frame(width: 44)
        }
    }
}

extension Color {
    init(hex: String) {
        let v = UInt64(hex.dropFirst(), radix: 16) ?? 0
        self.init(red: Double((v >> 16) & 255) / 255, green: Double((v >> 8) & 255) / 255, blue: Double(v & 255) / 255)
    }
    var hex: String? {
        guard let c = NSColor(self).usingColorSpace(.sRGB) else { return nil }
        return String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
    }
}
