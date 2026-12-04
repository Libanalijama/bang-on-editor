import CutEngine
import SwiftUI

/// Talk to the edit in your own words. Changes are applied as one undo step each and say what they did;
/// suggestions wait for Apply; questions come with buttons.
struct ChatView: View {
    @ObservedObject var store: EditorStore
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if store.chat.isEmpty { examples }
                        ForEach(store.chat) { t in bubble(t).id(t.id) }
                        if store.chatBusy {
                            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Thinking…").font(.caption).foregroundStyle(.secondary) }
                                .id("busy")
                        }
                    }
                    .padding(10)
                }
                .onAppear { proxy.scrollTo(store.chat.last?.id, anchor: .bottom) }
                .onChange(of: store.chat.count) { _ in withAnimation { proxy.scrollTo(store.chat.last?.id, anchor: .bottom) } }
                .onChange(of: store.chatBusy) { b in if b { withAnimation { proxy.scrollTo("busy", anchor: .bottom) } } }
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text(contextHint).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                HStack(alignment: .bottom, spacing: 6) {
                    TextField("Tell it what you want…", text: $draft, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...5)
                        .focused($focused)
                        .onSubmit(send)
                        .disabled(store.project == nil)
                    Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.system(size: 20)) }
                        .buttonStyle(.borderless)
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || store.chatBusy || store.project == nil)
                        .keyboardShortcut(.return, modifiers: [.command])
                        .help("Send (Return)")
                }
            }
            .padding(8)
        }
    }

    func send() {
        let t = draft
        draft = ""
        store.sendChat(t)
    }

    var contextHint: String {
        let words = store.story.entries
        guard !words.isEmpty else { return "" }
        if let s = store.selectedWords, s.upperBound < words.count {
            let text = words[s].map(\.word.text).joined(separator: " ")
            return "“this” = selected: \(text)"
        }
        if store.selectedClipID != nil { return "“this” = the selected clip" }
        return "“here” = playhead at \(formatTime(store.currentTime, fps: store.fps))"
    }

    var examples: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Say what you want, the way you'd tell an editor:").font(.caption).foregroundStyle(.secondary)
            ForEach(["Cut the bit where I say let me say that again",
                     "Make it punchier",
                     "What would make the opening stronger?",
                     "Take me to where I talk about Netflix"], id: \.self) { ex in
                Button { store.sendChat(ex) } label: { Text(ex).font(.caption).multilineTextAlignment(.leading) }
                    .buttonStyle(.link)
                    .disabled(store.project == nil || store.chatBusy)
            }
        }
    }

    @ViewBuilder
    func bubble(_ t: EditAgent.Turn) -> some View {
        if t.role == "user" {
            HStack {
                Spacer(minLength: 30)
                Text(t.text)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.85)))
                    .foregroundStyle(.white)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(t.text)
                    .font(.system(size: 13))
                    .foregroundStyle(t.failed ? Color.red : Color.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(t.applied, id: \.self) { a in
                    Label(a, systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11)).foregroundStyle(.green)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !t.suggestedPreview.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(t.suggestedPreview, id: \.self) { line in
                            Label(line, systemImage: "lightbulb").font(.system(size: 11)).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let d = t.suggestedDuration {
                            Text(String(format: "Edit would be %.1fs", d))
                                .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        }
                    }
                    if t.id == store.applicableSuggestionID {
                        Button("Apply") { store.applySuggestion(t.id) }.controlSize(.small).disabled(store.chatBusy)
                    }
                }
                if let q = t.question, !q.isEmpty {
                    Text(q).font(.system(size: 13, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                }
                if !t.options.isEmpty, t.id == store.chat.last?.id {
                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(t.options, id: \.self) { o in
                            Button(o) { store.sendChat(o) }.controlSize(.small).disabled(store.chatBusy)
                        }
                    }
                }
                if !t.applied.isEmpty, t.applied != ["Undid the last change"] {
                    HStack(spacing: 8) {
                        if t.previewAt != nil {
                            Button { store.preview(t) } label: { Label("Play it", systemImage: "play.fill") }.controlSize(.small)
                        }
                        if t.id == lastChangeID && store.canUndo {
                            Button { store.undoFromChat() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }.controlSize(.small)
                        }
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.12)))
        }
    }

    /// The most recent turn that changed the edit: only that one gets an Undo button.
    var lastChangeID: String? {
        store.chat.last(where: { !$0.applied.isEmpty })?.id
    }
}
