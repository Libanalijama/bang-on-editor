import Foundation

/// The editor's sound-effects library: the real recorded packs on this Mac (Downloads, Music, or any folder
/// added), sorted into kinds by their folder and file names. Ask places effects by kind ("a whoosh on the
/// title"), and every file stays where it is.
public struct SoundLibrary: Codable {
    public struct Entry: Codable, Equatable {
        public var path: String
        public var duration: Double
        public var kind: String
        public var name: String { (path as NSString).lastPathComponent }
    }
    public var entries: [Entry] = []
    public var folders: [String] = []
    public var scannedAt = Date.distantPast
    public init(entries: [Entry] = [], folders: [String] = [], scannedAt: Date = .distantPast) {
        self.entries = entries; self.folders = folders; self.scannedAt = scannedAt
    }

    /// Kinds and the words in folder or file names that mean them (first match wins, most specific first).
    public static let kinds: [(String, [String])] = [
        ("riser", ["riser", "rise", "build", "uplifter", "tension"]),
        ("reverse", ["reverse", "rev ", "suck"]),
        ("whoosh", ["whoosh", "woosh", "swoosh", "swish", "sweep", "swipe", "transition", "whip", "pass"]),
        ("impact", ["impact", "hit", "boom", "slam", "punch", "thud", "cinematic hit", "braam", "stomp", "drop"]),
        ("pop", ["pop", "bubble", "blip", "pluck"]),
        ("click", ["click", "tick", "tap", "mouse", "key", "button", "ui"]),
        ("ding", ["ding", "chime", "bell", "notification", "notify", "success", "coin"]),
        ("glitch", ["glitch", "digital", "static", "error", "stutter"]),
        ("camera", ["camera", "shutter", "snap", "flash"]),
        ("cash", ["cash", "register", "money", "ka-ching", "kaching"]),
        ("laugh", ["laugh", "crowd", "applause", "cheer", "audience"]),
        ("record scratch", ["scratch", "rewind"]),
        ("ambience", ["ambience", "ambient", "soundscape", "room tone", "nature", "atmos"]),
    ]

    public static func kind(of path: String) -> String? {
        func words(_ t: String) -> [String] { t.lowercased().split { !$0.isLetter }.map(String.init) }
        let name = words(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        let folders = words(path.split(separator: "/").dropLast().suffix(2).joined(separator: " "))
        // Whole words (plurals and -ing allowed), the file name first, then its folders.
        func has(_ ws: [String], _ key: String) -> Bool {
            let k = key.split(separator: " ").map(String.init)
            if k.count > 1 { return ws.joined(separator: " ").contains(key) }
            return ws.contains { $0 == key || $0 == key + "s" || $0 == key + "es" || $0 == key + "ing" || $0 == key + "er" || $0 == key + "ers" }
        }
        for ws in [name, folders] {
            for (k, keys) in kinds where keys.contains(where: { has(ws, $0.trimmingCharacters(in: .whitespaces)) }) { return k }
        }
        return nil
    }

    public static var file: String {
        let dir = NSHomeDirectory() + "/Library/Application Support/BangOnEditor"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir + "/sound-library.json"
    }

    /// The editor's own pack of clean one-shot effects (pops, clicks, hits, whooshes, dings, glitches, risers),
    /// installed with the app. Made in code or fitted from CC0 recordings: free to use anywhere.
    public static var packFolder: String { NSHomeDirectory() + "/Library/Application Support/BangOnEditor/Sounds" }

    public static var defaultFolders: [String] {
        [NSHomeDirectory() + "/Downloads", NSHomeDirectory() + "/Music", packFolder].filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// The saved library, rescanned when older than a day (or forced).
    public static func load(rescan: Bool = false, extraFolders: [String] = []) -> SoundLibrary {
        var lib = (try? JSONDecoder().decode(SoundLibrary.self, from: Data(contentsOf: URL(fileURLWithPath: file)))) ?? SoundLibrary()
        let folders = Array(Set(defaultFolders + lib.folders + extraFolders)).sorted()
        if rescan || lib.entries.isEmpty || Date().timeIntervalSince(lib.scannedAt) > 86400 || folders != lib.folders.sorted() {
            lib = scan(folders, previous: lib)
            try? JSONEncoder().encode(lib).write(to: URL(fileURLWithPath: file), options: .atomic)
        }
        return lib
    }

    /// The saved library as it is (scanned once if there is none yet), without a rescan: quick.
    public static func cached() -> SoundLibrary {
        // A folder added since the last scan (the editor's own pack, installed later) is scanned straight away.
        if let lib = try? JSONDecoder().decode(SoundLibrary.self, from: Data(contentsOf: URL(fileURLWithPath: file))),
           Set(defaultFolders).isSubset(of: Set(lib.folders)) { return lib }
        return load()
    }

    /// Short sound files (≤ 12 s, or ≤ 40 s for ambience) up to four folders deep, sorted into kinds.
    public static func scan(_ folders: [String], previous: SoundLibrary = SoundLibrary()) -> SoundLibrary {
        let known = Dictionary(previous.entries.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let exts: Set<String> = ["wav", "mp3", "aif", "aiff", "m4a", "ogg", "flac", "caf"]
        var out = SoundLibrary(entries: [], folders: folders, scannedAt: Date())
        let fm = FileManager.default
        for root in folders {
            guard let e = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil,
                                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in e {
                if e.level > 4 { e.skipDescendants(); continue }
                guard exts.contains(url.pathExtension.lowercased()), !url.lastPathComponent.hasPrefix("._"),
                      let k = kind(of: url.path) else { continue }
                guard let d = known[url.path]?.duration ?? Sound.probeDuration(url.path), d > 0.05, d <= (k == "ambience" ? 40 : 12) else { continue }
                // Several sounds in one file ("Cute Pop Sound Effects") would play all of them.
                let lower = url.lastPathComponent.lowercased()
                if k != "ambience", d > 2.5, ["effects", "sounds", "compilation", "pack", "collection"].contains(where: { lower.contains($0) }) { continue }
                out.entries.append(Entry(path: url.path, duration: d, kind: k))
            }
        }
        out.entries.sort { $0.path < $1.path }
        return out
    }

    public var counts: [(String, Int)] {
        Dictionary(grouping: entries, by: \.kind).map { ($0.key, $0.value.count) }.sorted { $0.1 > $1.1 }
    }

    /// One of this kind, varied: avoids the ones already used in the edit, shortest-fitting first for hits.
    public func pick(_ kind: String, avoiding used: Set<String>) -> Entry? {
        let k = kind.lowercased()
        var pool = entries.filter { $0.kind == k || $0.kind.contains(k) || k.contains($0.kind) }
        guard !pool.isEmpty else { return nil }
        // Short hits read best as one clean sound: the editor's own pack first (library packs often hold
        // several pops in one file, or a long tail).
        if ["pop", "click", "ding", "camera", "glitch", "impact"].contains(k) {
            let own = pool.filter { $0.path.hasPrefix(Self.packFolder + "/") }
            if !own.isEmpty { pool = own }
        }
        let fresh = pool.filter { !used.contains($0.path) }
        let list = fresh.isEmpty ? pool : fresh
        // Hits and pops: short ones read cleanly; whooshes: around a second.
        let target: Double = ["impact", "pop", "click", "ding", "camera"].contains(k) ? 1.2 : k == "whoosh" ? 1.2 : 3
        return list.min { a, b in
            let da = abs(a.duration - target), db = abs(b.duration - target)
            return da < db || (da == db && a.path < b.path)
        }
    }

    /// Copies effects the edit uses from the library folders into the project's own sfx folder and points the
    /// edit at the copies, so a project never depends on Downloads (or its privacy prompt) and moves as one folder.
    @discardableResult
    public static func adopt(_ p: inout Project, projectDir: String) -> Int {
        let fm = FileManager.default, dest = projectDir + "/sfx"
        let roots = (defaultFolders + cached().folders).map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        var moved: [String: String] = [:]
        for f in p.soundFiles where !f.path.hasPrefix(projectDir + "/") && roots.contains(where: { f.path.hasPrefix($0) }) {
            try? fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
            var target = dest + "/" + f.name
            var n = 2
            while fm.fileExists(atPath: target), (try? fm.attributesOfItem(atPath: target)[.size] as? Int) != (try? fm.attributesOfItem(atPath: f.path)[.size] as? Int) {
                target = dest + "/" + ((f.name as NSString).deletingPathExtension) + " \(n)." + (f.name as NSString).pathExtension; n += 1
            }
            if fm.fileExists(atPath: target) || (try? fm.copyItem(atPath: f.path, toPath: target)) != nil { moved[f.path] = target }
        }
        guard !moved.isEmpty else { return 0 }
        for i in p.soundFiles.indices { if let t = moved[p.soundFiles[i].path] { p.soundFiles[i].path = t } }
        for i in p.sounds.indices { if let t = moved[p.sounds[i].path] { p.sounds[i].path = t } }
        return moved.count
    }
}
