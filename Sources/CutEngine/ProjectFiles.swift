import Foundation

/// Stage 9: saving that survives a crash, a history of versions to go back to, undo that outlives the app,
/// and light proxy files so hours of 4K play smoothly.
public enum ProjectFiles {
    static var encoder: JSONEncoder {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e
    }
    static var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }

    /// Writes the project atomically (a crash mid-save leaves the last good file, never half of one).
    public static func save(_ p: Project, to path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try encoder.encode(p).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    public static func load(_ path: String) throws -> Project {
        guard let d = FileManager.default.contents(atPath: path) else { throw EngineError.other("Can't read \(path)") }
        return try decoder.decode(Project.self, from: d)
    }

    /// Where a project file's versions live: versions/<file name>/ beside it.
    public static func versionsDir(_ path: String) -> String {
        let dir = (path as NSString).deletingLastPathComponent
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return dir + "/versions/" + stem
    }

    static let stamp: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX"); return f }()

    /// Keeps a copy of the project as a version, at most one every `every` seconds unless `force`
    /// (before big changes: an Ask edit, an import, a restore). The newest `keep` are kept.
    @discardableResult
    public static func snapshot(_ p: Project, path: String, every: Double = 120, force: Bool = false, keep: Int = 100) -> String? {
        let dir = versionsDir(path), fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let list = versions(path)
        if !force, let last = list.first, Date().timeIntervalSince(last.date) < every { return nil }
        let out = dir + "/" + stamp.string(from: Date()) + ".json"
        guard (try? encoder.encode(p).write(to: URL(fileURLWithPath: out), options: .atomic)) != nil else { return nil }
        for old in versions(path).dropFirst(keep) { try? fm.removeItem(atPath: old.path) }
        return out
    }

    public struct Version: Identifiable { public var id: String { path }; public var path: String; public var date: Date }

    /// Newest first.
    public static func versions(_ path: String) -> [Version] {
        let dir = versionsDir(path)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .compactMap { n in stamp.date(from: (n as NSString).deletingPathExtension).map { Version(path: dir + "/" + n, date: $0) } }
            .sorted { $0.date > $1.date }
    }

    /// Undo history, kept beside the project so it survives quitting (the last 50 steps).
    public static func saveUndo(_ stack: [Project], path: String) {
        let out = versionsDir(path) + "/undo.json"
        try? FileManager.default.createDirectory(atPath: versionsDir(path), withIntermediateDirectories: true)
        try? encoder.encode(Array(stack.suffix(50))).write(to: URL(fileURLWithPath: out), options: .atomic)
    }

    public static func loadUndo(path: String) -> [Project] {
        (FileManager.default.contents(atPath: versionsDir(path) + "/undo.json")).flatMap { try? decoder.decode([Project].self, from: $0) } ?? []
    }
}

public enum Proxies {
    /// Footage bigger than HD (or high frame rate 4K) gets a proxy for playback.
    public static func needs(_ m: MediaAsset) -> Bool {
        m.width * m.height > 1920 * 1088 || (m.fps > 31 && m.width * m.height > 1280 * 720)
    }

    /// A 540p H.264 copy (hardware encoded, a keyframe every half second, picture only) with the same timing.
    public static func make(_ m: MediaAsset, projectDir: String) throws -> String {
        let dir = projectDir + "/proxies"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let out = dir + "/\(m.id).mp4", tmp = dir + "/\(m.id).tmp.mp4"
        if FileManager.default.fileExists(atPath: out) { return out }
        let ffmpeg = try Tools.require("ffmpeg")
        let gop = String(max(1, Int((m.fps / 2).rounded())))
        let r = try run(ffmpeg, ["-y", "-v", "error", "-hwaccel", "videotoolbox", "-i", m.path, "-map", "0:v:0", "-an",
                                 "-vf", "scale=-2:540", "-c:v", "h264_videotoolbox", "-b:v", "5M", "-g", gop, "-bf", "0",
                                 "-fps_mode", "passthrough", "-movflags", "+faststart", tmp], timeout: 4 * 3600)
        guard r.status == 0 else { try? FileManager.default.removeItem(atPath: tmp); throw EngineError.toolFailed("ffmpeg proxy", r.status, r.stderr) }
        // Same length as the original, or it isn't used (playback must line up with the sound).
        let d = Double((try? run(try Tools.require("ffprobe"), ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", tmp]))?
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        guard abs(d - m.duration) < 0.15 else {
            try? FileManager.default.removeItem(atPath: tmp)
            throw EngineError.other(String(format: "Proxy for %@ came out %.2fs long, not %.2fs", m.fileName, d, m.duration))
        }
        try FileManager.default.moveItem(atPath: tmp, toPath: out)
        return out
    }
}

import AVFoundation

/// Every AVFoundation export goes through here: one at a time (several at once were seen to hang forever
/// in AVFoundation), and a watchdog cancels an export whose progress stops for `stall` seconds, then retries.
public enum ExportQueue {
    static let gate = Gate(1)

    public static func run(stall: Double = 90, retries: Int = 1, progress: @escaping (Float) -> Void = { _ in },
                           make: () throws -> AVAssetExportSession) async throws {
        await gate.enter()
        defer { Task { await gate.leave() } }
        var attempt = 0
        while true {
            let s = try make()
            if let out = s.outputURL { try? FileManager.default.removeItem(at: out) }
            let box = SessionBox(s)
            let watchdog = Task {
                var last: Float = -1, since = Date()
                while !Task.isCancelled {
                    let p = box.session.progress
                    progress(p)
                    if p > last + 0.0005 { last = p; since = Date() }
                    else if Date().timeIntervalSince(since) > stall { box.stalled = true; box.session.cancelExport(); return }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            // Resumes on completion, or 15 s after a cancel that AVFoundation never answers.
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let once = Once(c)
                s.exportAsynchronously { once.resume() }
                Task {
                    while !box.stalled { try? await Task.sleep(nanoseconds: 500_000_000); if once.done { return } }
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    once.resume()
                }
            }
            watchdog.cancel()
            if s.status == .completed { progress(1); return }
            if box.stalled && attempt < retries { attempt += 1; continue }
            throw EngineError.other(box.stalled ? String(format: "Export stalled (no progress for %.0fs)", stall)
                                                : "Export failed: \(ExportQueue.describe(s.error))")
        }
    }

    /// The message with AVFoundation's code and the underlying cause, so a failure can be traced.
    static func describe(_ e: Error?) -> String {
        guard let e = e as NSError? else { return "unknown error" }
        var s = "\(e.localizedDescription) (\(e.domain) \(e.code))"
        if let r = e.localizedFailureReason { s += " — \(r)" }
        if let u = e.userInfo[NSUnderlyingErrorKey] as? NSError { s += " [underlying \(u.domain) \(u.code): \(u.localizedDescription)]" }
        return s
    }

    final class Once: @unchecked Sendable {
        private let lock = NSLock(); private var c: CheckedContinuation<Void, Never>?
        init(_ c: CheckedContinuation<Void, Never>) { self.c = c }
        var done: Bool { lock.lock(); defer { lock.unlock() }; return c == nil }
        func resume() { lock.lock(); let k = c; c = nil; lock.unlock(); k?.resume() }
    }

    final class SessionBox: @unchecked Sendable {
        let session: AVAssetExportSession
        var stalled = false
        init(_ s: AVAssetExportSession) { session = s }
    }
}
