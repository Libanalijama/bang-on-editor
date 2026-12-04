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
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { store.undo() }.keyboardShortcut("z").disabled(!store.canUndo)
                Button("Redo") { store.redo() }.keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!store.canRedo)
            }
            CommandMenu("Edit Cut") {
                Button("Split at Playhead  (S)") { store.splitAtPlayhead() }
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
                Menu("Add Graphic at Playhead") {
                    ForEach(Graphic.Kind.allCases, id: \.self) { k in Button(k.label) { store.addGraphic(k) } }
                }.disabled(store.project == nil)
                Button("Remove Selected Graphic  (⌫)") { store.removeSelectedGraphic() }.disabled(store.selectedGraphicID == nil)
            }
            CommandMenu("Export") {
                Button("Movie — HEVC, full resolution…") { store.exportMovie(.hevcHigh) }.keyboardShortcut("e")
                Button("Movie — ProRes 422 master…") { store.exportMovie(.proResMaster) }
                Button("Timeline for Resolve / Premiere (OTIO)…") { store.exportTimeline() }
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var store: EditorStore
    @State private var dropTarget = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                    PlayerView(player: store.player, graphics: store.graphicsLayer, renderSize: store.renderSize, onReady: { store.holdFrame = nil })
                        .background(Color.black)
                        .overlay {
                            if let img = store.holdFrame {
                                Image(decorative: img, scale: 1).resizable().aspectRatio(contentMode: .fit)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black)
                                    .allowsHitTesting(false)
                            }
                        }
                        .overlay { if store.project == nil { emptyState } }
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
        .onDrop(of: [.fileURL], isTargeted: $dropTarget) { providers in
            // Several files dropped together become one project (or join the open one).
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
                    if store.project != nil { store.addClips(sorted) } else { store.importClips(sorted) }
                }
            }
            return true
        }
        .overlay { if dropTarget { RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 4).padding(4) } }
        .alert("Something went wrong", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK") { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
    }

    var toolbar: some View {
        HStack(spacing: 10) {
            Text(store.project?.name ?? "Bang On Editor").font(.headline)
            if let a = store.primaryAsset {
                Text("\(a.width)×\(a.height) · \(String(format: "%.2f", a.fps)) fps").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { store.chooseImport() } label: { Label("Import", systemImage: "square.and.arrow.down") }
            if store.project != nil {
                Picker("Pacing", selection: Binding(get: { store.project?.pacing ?? .tight }, set: { store.setPacing($0) })) {
                    ForEach(Pacing.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 230)
                .help("How much of each pause to keep")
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
            Button { store.splitAtPlayhead() } label: { Label("Split", systemImage: "scissors") }.help("Split at playhead (S)").disabled(store.project == nil)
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
            Text("Space play · J K L shuttle · ← → frame · ↑ ↓ edits · S split · ⌫ delete · ⌘Z undo")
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
    var graphics: CALayer?
    var renderSize: CGSize
    var onReady: () -> Void = {}

    final class LayerView: NSView {
        let playerLayer = AVPlayerLayer()
        var observation: NSKeyValueObservation?
        /// Graphics ride on the player's clock, drawn at movie size and scaled onto the picture.
        let sync = AVSynchronizedLayer()
        var graphics: CALayer?
        var renderSize = CGSize(width: 1920, height: 1080)
        override func layout() { super.layout(); place() }
        func place() {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            let r = playerLayer.videoRect.isEmpty ? bounds : playerLayer.videoRect
            sync.frame = r
            if let g = graphics {
                g.anchorPoint = .zero; g.position = .zero
                g.bounds = CGRect(origin: .zero, size: renderSize)
                g.setAffineTransform(CGAffineTransform(scaleX: r.width / renderSize.width, y: r.height / renderSize.height))
            }
            CATransaction.commit()
        }
        override init(frame: NSRect) {
            super.init(frame: frame)
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = NSColor.black.cgColor
            layer = playerLayer
            wantsLayer = true
            playerLayer.addSublayer(sync)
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
    func updateNSView(_ v: LayerView, context: Context) {
        if v.sync.playerItem !== player.currentItem { v.sync.playerItem = player.currentItem }
        if v.graphics !== graphics || v.renderSize != renderSize {
            v.graphics?.removeFromSuperlayer()
            v.graphics = graphics
            v.renderSize = renderSize
            if let g = graphics { v.sync.addSublayer(g) }
        }
        v.place()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { v.place() }   // videoRect settles once the item loads
    }
}
