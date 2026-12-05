import Foundation

/// Stock footage from Pexels (free to use, no credit needed): the edit agent asks for "stock" by what it
/// should show; the clip is downloaded into the project's broll folder and laid over the words as B-roll.
/// Needs a free Pexels API key (pexels.com/api), saved in the app's settings or in PEXELS_API_KEY.
public enum Stock {
    public static var keyFile: String {
        let dir = NSHomeDirectory() + "/Library/Application Support/BangOnEditor"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir + "/pexels-key"
    }

    public static var apiKey: String? {
        if let k = ProcessInfo.processInfo.environment["PEXELS_API_KEY"], !k.isEmpty { return k }
        let k = (try? String(contentsOfFile: keyFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return k?.isEmpty == false ? k : nil
    }

    /// Without a Pexels key, stock comes from this folder of the editor's own clips (named for what they show).
    public static var localFolder: String { NSHomeDirectory() + "/Library/Application Support/BangOnEditor/B-roll" }

    /// The local clip whose name best matches the query (shared words), unused ones first; copied into the project.
    public static func pickLocal(_ query: String, avoid: Set<String>, into dir: String) throws -> String {
        let fm = FileManager.default
        let exts: Set<String> = ["mp4", "mov", "m4v"]
        let files = ((try? fm.contentsOfDirectory(atPath: localFolder)) ?? [])
            .filter { exts.contains(($0 as NSString).pathExtension.lowercased()) && !$0.hasPrefix(".") }.sorted()
        guard !files.isEmpty else { throw EngineError.other("No stock: no Pexels key and no clips in \(localFolder)") }
        func words(_ t: String) -> Set<String> {
            Set(t.lowercased().split { !$0.isLetter }.map { w in w.hasSuffix("s") && w.count > 3 ? String(w.dropLast()) : String(w) }.filter { $0.count > 2 })
        }
        let q = words(query)
        let ranked = files.map { f in (f, words((f as NSString).deletingPathExtension).intersection(q).count) }
            .sorted { a, b in
                let ua = avoid.contains(a.0), ub = avoid.contains(b.0)
                return ua != ub ? !ua : a.1 != b.1 ? a.1 > b.1 : a.0 < b.0
            }
        let name = ranked[0].0
        let folder = dir + "/broll"
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let dest = folder + "/" + name
        if !fm.fileExists(atPath: dest) { try fm.copyItem(atPath: localFolder + "/" + name, toPath: dest) }
        return dest
    }

    public static func saveKey(_ key: String) {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if k.isEmpty { try? FileManager.default.removeItem(atPath: keyFile); return }
        FileManager.default.createFile(atPath: keyFile, contents: Data(k.utf8), attributes: [.posixPermissions: 0o600])
    }

    struct Search: Decodable { var videos: [Video] }
    struct Video: Decodable { var id: Int; var duration: Double; var width: Int; var height: Int; var video_files: [File] }
    struct File: Decodable { var link: String; var width: Int?; var height: Int?; var file_type: String? }

    /// The best landscape clip for `query`, at most 1920 wide, at least `minSeconds` long where there is one,
    /// skipping Pexels ids in `avoid`. Returns its local path and id.
    public static func fetch(_ query: String, minSeconds: Double = 6, avoid: Set<Int> = [], into dir: String) async throws -> (path: String, id: Int) {
        guard let key = apiKey else {
            throw EngineError.other("Stock footage needs a free Pexels API key (pexels.com/api) — add it in Settings")
        }
        var c = URLComponents(string: "https://api.pexels.com/videos/search")!
        c.queryItems = [.init(name: "query", value: query), .init(name: "per_page", value: "15"), .init(name: "orientation", value: "landscape")]
        var req = URLRequest(url: c.url!)
        req.setValue(key, forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 30
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw EngineError.other("Pexels refused the search (\((resp as? HTTPURLResponse)?.statusCode ?? 0)) — check the API key")
        }
        let found = try JSONDecoder().decode(Search.self, from: data).videos.filter { !avoid.contains($0.id) && $0.width >= $0.height }
        guard !found.isEmpty else { throw EngineError.other("No stock footage of “\(query)”") }
        // Pexels ranks by relevance: the first long-enough one, else the longest of the top five.
        let v = found.first { $0.duration >= minSeconds } ?? found.prefix(5).max { $0.duration < $1.duration }!
        let mp4 = v.video_files.filter { ($0.file_type ?? "video/mp4") == "video/mp4" && ($0.width ?? 0) > 0 }
        guard let f = mp4.filter({ ($0.width ?? 0) <= 1920 }).max(by: { ($0.width ?? 0) < ($1.width ?? 0) }) ?? mp4.min(by: { ($0.width ?? 0) < ($1.width ?? 0) }),
              let url = URL(string: f.link) else { throw EngineError.other("No downloadable file for “\(query)”") }
        let folder = dir + "/broll"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let slug = query.lowercased().split { !$0.isLetter && !$0.isNumber }.prefix(4).joined(separator: "-")
        let dest = folder + "/\(slug.isEmpty ? "stock" : slug)-pexels-\(v.id).mp4"
        if !FileManager.default.fileExists(atPath: dest) {
            let (tmp, r) = try await URLSession.shared.download(from: url)
            guard (r as? HTTPURLResponse)?.statusCode == 200 else { throw EngineError.other("Couldn't download stock for “\(query)”") }
            try FileManager.default.moveItem(at: tmp, to: URL(fileURLWithPath: dest))
        }
        return (dest, v.id)
    }

    /// Turns the agent's "stock" steps into B-roll steps: downloads each clip and probes it. The new clips
    /// are returned to be added to the project (`attach`) before the steps are applied.
    public static func prepare(_ ops: [EditAgent.Operation], projectDir dir: String,
                               progress: @escaping (String) -> Void = { _ in }) async -> (ops: [EditAgent.Operation], media: [MediaAsset], notes: [String]) {
        var out: [EditAgent.Operation] = [], media: [MediaAsset] = [], notes: [String] = []
        // Clips already in the project are not picked again.
        var usedLocal = Set<String>()
        func get(_ q: String, _ min: Double) async throws -> String {
            if apiKey == nil {
                let path = try pickLocal(q, avoid: usedLocal, into: dir)
                usedLocal.insert((path as NSString).lastPathComponent); return path
            }
            let got = try await fetch(q, minSeconds: min, avoid: used, into: dir)
            used.insert(got.id); return got.path
        }
        var used = Set(((try? FileManager.default.contentsOfDirectory(atPath: dir + "/broll")) ?? []).compactMap { n -> Int? in
            n.range(of: "-pexels-").flatMap { Int(n[$0.upperBound...].prefix { $0.isNumber }) }
        })
        for var o in ops {
            if o.op == "graphic", let qs = o.stock, !qs.isEmpty {
                // Footage shown inside a graphic: downloaded, handed to the designer as files.
                var files: [String] = []
                for q in qs {
                    progress("Finding stock footage: \(q)")
                    do { files.append(try await get(q, 4)) }
                    catch { notes.append("stock “\(q)” for a graphic: \(error.localizedDescription)") }
                }
                o.files = (o.files ?? []) + files
                out.append(o); continue
            }
            guard o.op == "stock" else { out.append(o); continue }
            guard let q = o.query ?? o.brief, !q.isEmpty else { notes.append("stock: needs a query"); continue }
            progress("Finding stock footage: \(q)")
            do {
                let m = try await MediaProbe.probe(path: try await get(q, 6))
                media.append(m)
                o.op = "broll"; o.asset = m.id
                out.append(o)
            } catch { notes.append("stock “\(q)”: \(error.localizedDescription)") }
        }
        return (out, media, notes)
    }

    /// Adds downloaded clips to the project as B-roll (not story clips).
    public static func attach(_ media: [MediaAsset], to p: inout Project) {
        for m in media where !p.media.contains(where: { $0.id == m.id }) { p.media.append(m) }
        for m in media { p.broll.insert(m.id) }
    }
}
