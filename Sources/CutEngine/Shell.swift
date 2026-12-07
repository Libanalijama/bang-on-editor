import Foundation

public enum EngineError: LocalizedError {
    case toolMissing(String)
    case toolFailed(String, Int32, String)
    case badMedia(String)
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .toolMissing(let t): return "\(t) was not found. Install it with Homebrew (brew install \(t))."
        case .toolFailed(let t, let code, let err): return "\(t) failed (exit \(code)): \(err.suffix(400))"
        case .badMedia(let m): return m
        case .other(let m): return m
        }
    }
}

/// Finds command-line tools even when the app is launched from Finder (which gives it a bare PATH).
public enum Tools {
    static let searchDirs: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "/usr/bin", "/bin"]
    }()

    public static func find(_ name: String) -> String? {
        for d in searchDirs {
            let p = "\(d)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    public static func require(_ name: String) throws -> String {
        guard let p = find(name) else { throw EngineError.toolMissing(name) }
        return p
    }

    public static var whisperModel: String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["BOE_WHISPER_MODEL"] { candidates.append(env) }
        candidates += [
            "\(home)/Library/Application Support/BangOnEditor/models/ggml-small.en.bin",
            "\(home)/.cache/hyperframes/whisper/models/ggml-small.en.bin",
            "\(home)/.cache/whisper/ggml-small.en.bin",
        ]
        if let found = candidates.first(where: { fm.fileExists(atPath: $0) }) { return found }
        // Any other Whisper model put in the app's models folder (large-v3-turbo, medium …).
        let dir = "\(home)/Library/Application Support/BangOnEditor/models"
        return (try? fm.contentsOfDirectory(atPath: dir))?.filter { $0.hasPrefix("ggml-") && $0.hasSuffix(".bin") }.sorted()
            .map { dir + "/" + $0 }.first { fm.fileExists(atPath: $0) }
    }
}

public struct ShellResult {
    public var status: Int32
    public var stdout: String
    public var stderr: String
}

/// Runs a tool with arguments passed directly (no shell), with an optional time limit.
@discardableResult
public func run(_ tool: String, _ args: [String], stdin: String? = nil, timeout: TimeInterval = 0, cwd: String? = nil) throws -> ShellResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = (Tools.searchDirs + [env["PATH"] ?? ""]).joined(separator: ":")
    p.environment = env

    let outPipe = Pipe(), errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    let inPipe = Pipe()
    p.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe

    // Read both pipes on background queues so a chatty tool can't block on a full pipe.
    var outData = Data(), errData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async { outData = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    group.enter()
    DispatchQueue.global().async { errData = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }

    try p.run()
    if let stdin {
        inPipe.fileHandleForWriting.write(stdin.data(using: .utf8)!)
        try? inPipe.fileHandleForWriting.close()
    }
    if timeout > 0 {
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); Thread.sleep(forTimeInterval: 0.3); if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    }
    p.waitUntilExit()
    group.wait()
    return ShellResult(status: p.terminationStatus,
                       stdout: String(decoding: outData, as: UTF8.self),
                       stderr: String(decoding: errData, as: UTF8.self))
}
