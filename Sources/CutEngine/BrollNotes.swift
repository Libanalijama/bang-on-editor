import Foundation

/// Looks at B-roll clips (three frames each, side by side) and writes one line on what each shows, so the AI can lay
/// the right shot over the right words. One Claude call for all of them.
public enum BrollNotes {
    /// Clips with (almost) no speech are pictures to cut to, not part of the story.
    public static func looksLikeBroll(duration: Double, words: Int) -> Bool {
        duration >= 1 && (words == 0 || (Double(words) / duration < 0.35 && words < 12))
    }

    public static func describe(_ media: [MediaAsset], projectDir: String, progress: @escaping (String) -> Void = { _ in }) -> [String: String] {
        guard !media.isEmpty, let ffmpeg = Tools.find("ffmpeg"), let claude = Tools.find("claude") else { return [:] }
        let dir = projectDir + "/cache/broll-notes"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var lines: [String] = []
        for (k, m) in media.prefix(60).enumerated() {
            progress("Looking at B-roll \(k + 1) of \(min(60, media.count))")
            let out = dir + "/\(m.id).jpg"
            if !FileManager.default.fileExists(atPath: out) {
                let fps = String(format: "%.4f", 3 / max(0.5, m.duration))
                _ = try? run(ffmpeg, ["-v", "error", "-y", "-i", m.path, "-vf", "fps=\(fps),scale=320:-2,tile=3x1", "-frames:v", "1", "-q:v", "4", out], timeout: 120)
            }
            if FileManager.default.fileExists(atPath: out) { lines.append("\(m.id): \(out) (\(m.fileName), \(String(format: "%.1f", m.duration)) s)") }
        }
        guard !lines.isEmpty else { return [:] }
        progress("Describing the B-roll")
        let prompt = """
        Each image below is three frames from one B-roll clip of a video shoot (start, middle, end). Read every image \
        with the Read tool, then describe what each clip shows in one short line an editor would search by: the \
        subject, the action, the place, the shot type (wide, close-up, drone, handheld, slow motion), the mood. No \
        guessing names of people.
        \(lines.joined(separator: "\n"))
        Answer with only JSON: {"<id>": "one line", ...}
        """
        guard let r = try? run(claude, ["-p", "--output-format", "text", "--allowedTools", "Read", "--permission-mode", "acceptEdits"],
                               stdin: prompt, timeout: 900, cwd: dir), r.status == 0,
              let s = r.stdout.firstIndex(of: "{"), let e = r.stdout.lastIndex(of: "}"),
              let j = try? JSONSerialization.jsonObject(with: Data(r.stdout[s...e].utf8)) as? [String: String] else { return [:] }
        let ids = Set(media.map(\.id))
        return j.filter { ids.contains($0.key) && !$0.value.isEmpty }
    }
}
