import AppKit
import AVFoundation
import CutEngine
import SwiftUI

/// Lets clips be opened from Finder ("Open With" / dropping on the Dock icon / `open -a`).
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var pendingOpen: (([URL]) -> Void)?
    static var queued: [URL] = []
    /// Files opened from the Finder (or `open`): several clips at once become one project.
    func application(_ application: NSApplication, open urls: [URL]) {
        if let h = Self.pendingOpen { h(urls) } else { Self.queued += urls }
    }
}

@main
struct BangOnEditorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var store = EditorStore()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true) }
    }

    var body: some Scene {
        WindowGroup("Bang On Editor") {
            ContentView(store: store)
                .frame(minWidth: 1100, minHeight: 720)
                .onAppear {
                    AppDelegate.pendingOpen = { urls in Task { @MainActor in store.open(urls) } }
                    if !AppDelegate.queued.isEmpty { store.open(AppDelegate.queued) }
                    AppDelegate.queued = []
                }
        }
        .handlesExternalEvents(matching: [])
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Project from Clips…") { store.chooseImport() }.keyboardShortcut("i")
                Button("Add Clips…") { store.chooseAdd() }.keyboardShortcut("i", modifiers: [.command, .shift]).disabled(store.project == nil)
                Button("Open Project…") { store.chooseOpen() }.keyboardShortcut("o")
                Menu("Open Recent") {
                    ForEach(store.recents.prefix(12)) { r in Button(r.name) { store.openProject(at: r.path) } }
                }
                Button("Close Project") { store.closeProject() }.keyboardShortcut("w", modifiers: [.command, .shift]).disabled(store.project == nil)
                Divider()
                Button("Project Versions…") { store.showVersions = true }.disabled(store.project == nil)
                Toggle("Play from Proxies", isOn: $store.useProxies)
                Toggle("Play Graphics Live (instant changes)", isOn: $store.liveGraphics)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { store.undo() }.keyboardShortcut("z").disabled(!store.canUndo)
                Button("Redo") { store.redo() }.keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!store.canRedo)
            }
            CommandMenu("Edit Cut") {
                Button("Add Edit (Split at Playhead)") { store.splitAtPlayhead() }.keyboardShortcut("k")
                Button("Ripple Trim Previous Edit to Playhead  (Q)") { store.rippleTrim(toPlayhead: true) }
                Button("Ripple Trim Next Edit to Playhead  (W)") { store.rippleTrim(toPlayhead: false) }
                Button("Mark In  (I)") { store.markIn = store.currentTime }
                Button("Mark Out  (O)") { store.markOut = store.currentTime }
                Button("Extract In to Out  (')") { store.extractMarked() }
                Button("Apply Cross Dissolve at Nearest Cut") { store.applyTransition("dissolve") }.keyboardShortcut("d")
                Button("Copy Timeline Item") { store.copySelection() }
                Button("Paste at Playhead") { store.pasteAtPlayhead() }
                Button("Zoom to Fit  (\\)") { store.zoomToFit() }
                Button(store.snapping ? "Turn Snapping Off  (S)" : "Turn Snapping On  (S)") { store.snapping.toggle() }
                Button("Auto-Edit Everything") { store.autoEdit() }.disabled(store.project == nil || store.busy)
                Button("Delete Selected  (⌫)") { store.deleteSelectedClip() }
                Divider()
                ForEach(Pacing.allCases, id: \.self) { p in
                    Button("Pacing: \(p.label)") { store.setPacing(p) }
                }
            }
            CommandMenu("Timeline") {
                Button("Add B-roll at Playhead…") { store.chooseBroll() }.keyboardShortcut("b", modifiers: [.command, .shift]).disabled(store.project == nil)
                Button("Remove Selected B-roll  (⌫)") { store.removeSelectedOverlay() }.disabled(store.selectedOverlayID == nil)
                Divider()
                Button("Dissolve at Nearest Cut") { store.toggleDissolve() }.keyboardShortcut("t")
                Button("Sound Earlier at Nearest Cut (J-cut)") { store.nudgeSound(0.25) }.keyboardShortcut("[", modifiers: [.command, .option])
                Button("Sound Later at Nearest Cut (L-cut)") { store.nudgeSound(-0.25) }.keyboardShortcut("]", modifiers: [.command, .option])
                Divider()
                Button("Add Marker  (M)") { store.addMarkerHere() }
                Divider()
                Button("New Graphic at Playhead…") { store.showNewGraphic = true }
                    .keyboardShortcut("g", modifiers: [.command]).disabled(store.project == nil)
                Button("Remove Selected Graphic  (⌫)") { store.removeSelectedGraphic() }.disabled(store.selectedGraphicID == nil)
                Divider()
                Button("Add Music at Playhead…") { store.chooseSound(.music) }.keyboardShortcut("m", modifiers: [.command, .shift])
                Button("Add Sound Effect at Playhead…") { store.chooseSound(.sfx) }.keyboardShortcut("k", modifiers: [.command, .shift])
                Toggle("Subtitles", isOn: Binding(get: { store.project?.subtitles != nil }, set: { store.setSubtitles($0) }))
                    .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(store.project == nil)
                Button("Captions…") { store.showCaptions = true }.disabled(store.project == nil)
                Button("Colour…") { store.showColor = true }.keyboardShortcut("l", modifiers: [.command, .shift]).disabled(store.project == nil)
                Button("Match a Reference Video…") { store.chooseReference() }.disabled(store.project == nil || store.busy)
                Button("Remove Selected Sound  (⌫)") { store.removeSelectedSound() }.disabled(store.selectedSoundID == nil)
            }
            CommandMenu("Export") {
                Button("Movie — HEVC, full resolution…") { store.exportMovie(.hevcHigh) }.keyboardShortcut("e")
                Button("Movie — ProRes 422 master…") { store.exportMovie(.proResMaster) }
                Button("Timeline for Premiere / Resolve (XML)…") { store.exportPremiere() }
                Button("Timeline for Resolve (OTIO)…") { store.exportTimeline() }
                Divider()
                Toggle("Bring Loudness to −14 LUFS (YouTube)", isOn: Binding(get: { store.project?.mix.loudness != nil },
                                                                            set: { store.setLoudness($0 ? -14 : nil) }))
            }
        }
        Settings { SettingsView() }
    }
}

/// What the app opens on: start a project, open one, or pick up a recent one in one click.
struct StartView: View {
    @ObservedObject var store: EditorStore

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                Text("Bang On Editor").font(.system(size: 28, weight: .bold))
                Text("Drop clips anywhere in this window to start a project, or drop a project folder to open it.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button { store.chooseImport() } label: {
                    Label("New Project from Clips…", systemImage: "plus.rectangle.on.rectangle").frame(maxWidth: .infinity, alignment: .leading)
                }
                .controlSize(.large).buttonStyle(.borderedProminent).keyboardShortcut("i")
                Button { store.chooseOpen() } label: {
                    Label("Open Project…", systemImage: "folder").frame(maxWidth: .infinity, alignment: .leading)
                }
                .controlSize(.large)
                Spacer()
                Button("Show Projects Folder in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: EditorStore.projectsRoot)) }
                    .buttonStyle(.link)
            }
            .padding(32)
            .frame(width: 340)
            .frame(maxHeight: .infinity)
            .background(.quaternary.opacity(0.4))

            VStack(alignment: .leading, spacing: 0) {
                Text("Recent Projects").font(.headline).padding(.horizontal, 24).padding(.top, 28).padding(.bottom, 10)
                if store.recents.isEmpty {
                    Text("No projects yet. Start one with your clips.").foregroundStyle(.secondary).padding(24)
                    Spacer()
                } else {
                    List(store.recents) { r in
                        Button { store.openProject(at: r.path) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "film").font(.title2).foregroundStyle(.secondary).frame(width: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.name).font(.body.weight(.medium)).lineLimit(1)
                                    Text(r.folder).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Text(r.modified, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Open") { store.openProject(at: r.path) }
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: r.path)]) }
                            Button("Remove from List") { store.forgetRecent(r.path) }
                        }
                    }
                    .listStyle(.inset)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { store.refreshRecents() }
    }
}

/// Bang On Editor › Settings…: the Pexels key for stock footage.
struct SettingsView: View {
    @State private var key = Stock.apiKey ?? ""
    @State private var saved = false

    var body: some View {
        Form {
            Section("Stock footage (Pexels)") {
                SecureField("API key", text: $key)
                Text("Lets Ask download stock clips for B-roll and graphics. Free: sign up at pexels.com/api and paste the key here.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Save") { Stock.saveKey(key); saved = true }
                    if saved { Text(Stock.apiKey == nil ? "Removed" : "Saved").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

struct ContentView: View {
    @ObservedObject var store: EditorStore
    @State private var dropTarget = false

    var body: some View {
        Group {
            if store.project == nil && !store.busy { StartView(store: store) } else { editor }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTarget) { providers in
            // Several files dropped together become one project (or join the open one); a project folder opens.
            let group = DispatchGroup()
            var urls: [URL] = []
            let lock = NSLock()
            for p in providers {
                group.enter()
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { lock.lock(); urls.append(url); lock.unlock() }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                let sorted = urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                Task { @MainActor in
                    if store.project != nil, !sorted.contains(where: { EditorStore.projectFile(in: $0) != nil }) { store.addClips(sorted) } else { store.open(sorted) }
                }
            }
            return true
        }
        .overlay { if dropTarget { RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 4).padding(4) } }
        .alert("Something went wrong", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK") { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
    }

    var editor: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                    PlayerView(player: store.player, onReady: { store.holdFrame = nil })
                        .background(Color.black)
                        .overlay {
                            if let img = store.holdFrame {
                                Image(decorative: img, scale: 1).resizable().aspectRatio(contentMode: .fit)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black)
                                    .allowsHitTesting(false)
                            }
                        }
                        .overlay {
                            GeometryReader { geo in
                                let rs = store.renderSize
                                let k = min(geo.size.width / max(1, rs.width), geo.size.height / max(1, rs.height))
                                let rect = CGRect(x: (geo.size.width - rs.width * k) / 2, y: (geo.size.height - rs.height * k) / 2,
                                                  width: rs.width * k, height: rs.height * k)
                                ZStack {
                                    LiveGraphicsLayer(store: store, videoRect: rect)
                                    SubtitleOverlay(store: store, videoRect: rect)
                                }
                            }
                            .allowsHitTesting(false)
                        }
                        .overlay { if store.project == nil { emptyState } }
                        .sheet(isPresented: $store.showNewGraphic) { NewGraphicSheet(store: store) }
                .sheet(isPresented: $store.showCaptions) { CaptionsSheet(store: store) }
                .sheet(isPresented: $store.showVersions) { VersionsSheet(store: store) }
                .sheet(isPresented: $store.showColor) { ColorSheet(store: store) }
                    transport
                }
                .frame(minWidth: 640)
                SidePanel(store: store)
                    .frame(minWidth: 280, idealWidth: 340, maxWidth: 480)
            }
            Divider()
            TimelineView(store: store)
            statusBar
        }
    }

    var toolbar: some View {
        HStack(spacing: 10) {
            Text(store.project?.name ?? "Bang On Editor").font(.headline)
            if let a = store.primaryAsset {
                Text("\(a.width)×\(a.height) · \(String(format: "%.2f", a.fps)) fps").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { store.closeProject() } label: { Label("Projects", systemImage: "square.grid.2x2") }.help("All projects (⇧⌘W)")
            Button { store.chooseImport() } label: { Label("New", systemImage: "plus") }.help("New project from clips (⌘I)")
            if store.project != nil {
                Picker("Pacing", selection: Binding(get: { store.project?.pacing ?? .tight }, set: { store.setPacing($0) })) {
                    ForEach(Pacing.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 230)
                .help("How much of each pause to keep")
                Picker("Tool", selection: $store.tool) {
                    Image(systemName: "cursorarrow").help("Selection tool (V)").tag(EditTool.select)
                    Image(systemName: "scissors").help("Razor tool (C)").tag(EditTool.razor)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 80)
                Toggle(isOn: $store.snapping) { Image(systemName: "arrow.left.and.line.vertical.and.arrow.right") }
                    .toggleStyle(.button).help("Snapping (S)")
                Button { store.autoEdit() } label: { Label("Auto-Edit", systemImage: "wand.and.stars") }
                    .buttonStyle(.borderedProminent).disabled(store.busy || store.project == nil)
                    .help("The AI makes the full first edit: cuts, B-roll, graphics, subtitles, sound")
                Button { store.undo() } label: { Image(systemName: "arrow.uturn.backward") }.disabled(!store.canUndo).help("Undo ⌘Z")
                Button { store.redo() } label: { Image(systemName: "arrow.uturn.forward") }.disabled(!store.canRedo).help("Redo ⇧⌘Z")
                Menu {
                    Button("Movie — HEVC, full resolution") { store.exportMovie(.hevcHigh) }
                    Button("Movie — ProRes 422 master") { store.exportMovie(.proResMaster) }
                    Button("Timeline for Resolve / Premiere (OTIO)") { store.exportTimeline() }
                } label: { Label("Export", systemImage: "square.and.arrow.up") }
                .frame(width: 100)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    var transport: some View {
        HStack(spacing: 14) {
            Button { store.jumpToEdit(-1) } label: { Image(systemName: "backward.end.fill") }.help("Previous edit (↑)")
            Button { store.step(frames: -1) } label: { Image(systemName: "backward.frame.fill") }.help("Back one frame (←)")
            Button { store.togglePlay() } label: { Image(systemName: store.isPlaying ? "pause.fill" : "play.fill").frame(width: 18) }.help("Play / pause (space)")
            Button { store.step(frames: 1) } label: { Image(systemName: "forward.frame.fill") }.help("Forward one frame (→)")
            Button { store.jumpToEdit(1) } label: { Image(systemName: "forward.end.fill") }.help("Next edit (↓)")
            Text("\(formatTime(store.currentTime, fps: store.fps))  /  \(formatTime(store.duration, fps: store.fps))")
                .font(.system(size: 13, design: .monospaced))
            Spacer()
            Button { store.splitAtPlayhead() } label: { Label("Cut", systemImage: "scissors") }.help("Add edit at playhead (⌘K)").disabled(store.project == nil)
            Image(systemName: "minus.magnifyingglass").foregroundStyle(.secondary)
            Slider(value: Binding(get: { log(store.zoom) }, set: { store.zoom = exp($0) }), in: log(4)...log(800)).frame(width: 140)
            Image(systemName: "plus.magnifyingglass").foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    var statusBar: some View {
        HStack {
            if store.busy { ProgressView().controlSize(.small) }
            if let p = store.exportProgress { ProgressView(value: Double(p)).frame(width: 160) }
            Text(store.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if let ps = store.proxyStatus {
                ProgressView().controlSize(.mini)
                Text(ps).font(.caption).foregroundStyle(.secondary)
            }
            Text("Space play · J K L · I/O marks · V select · C razor · ⌘K cut · Q/W ripple trim · S snap · \\ fit · ⌫ ripple delete · ⌘Z undo")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
    }

    var emptyState: some View {
        VStack(spacing: 12) {
            if store.busy {
                ProgressView()
                Text(store.status).foregroundStyle(.white)
            } else {
                Image(systemName: "film.stack").font(.system(size: 44)).foregroundStyle(.white.opacity(0.6))
                Text("Drop your clips here (one or a whole shoot), or").foregroundStyle(.white.opacity(0.8))
                Button("Choose Clips…") { store.chooseImport() }
            }
        }
    }
}

/// AVPlayerLayer in a plain view: frame-accurate, no built-in controls.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    var onReady: () -> Void = {}

    final class LayerView: NSView {
        let playerLayer = AVPlayerLayer()
        var observation: NSKeyValueObservation?
        override init(frame: NSRect) {
            super.init(frame: frame)
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = NSColor.black.cgColor
            layer = playerLayer
            wantsLayer = true
        }
        required init?(coder: NSCoder) { fatalError() }
    }

    func makeNSView(context: Context) -> LayerView {
        let v = LayerView()
        v.playerLayer.player = player
        let ready = onReady
        v.observation = v.playerLayer.observe(\.isReadyForDisplay, options: [.new]) { layer, _ in
            if layer.isReadyForDisplay { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { ready() } }
        }
        return v
    }
    func updateNSView(_ v: LayerView, context: Context) {}
}
