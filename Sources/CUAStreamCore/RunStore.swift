import Foundation

public enum RunState: String, Codable, Sendable {
    case starting, live, stopped, taken_over, error
}

public struct ControlFile: Codable, Equatable, Sendable {
    public var run_id: String
    public var state: RunState
    public var reason: String?
    public var ts: Double
    public init(run_id: String, state: RunState, reason: String? = nil, ts: Double = now()) {
        self.run_id = run_id; self.state = state; self.reason = reason; self.ts = ts
    }
}

public struct StatusFile: Codable, Equatable, Sendable {
    public var run_id: String
    public var state: RunState
    public var pid: Int32
    public var fps: Int
    public var seq: Int
    public var frames_written: Int
    public var frames_dropped: Int
    public var last_frame_ts: Double?
    public var last_activity_ts: Double?
    public var diff: Double?
    public var threshold: Double
    public var quiet_ms: Double
    public var guard_live: Bool
    public var guard_degraded: String?
    public var target: String
    public var width: Int
    public var height: Int
    public var recording: String?
    public var error: String?
    public var missing: [String]?
    public var heartbeat_ts: Double
    public var takeover_events: Int
    public init(run_id: String, state: RunState, pid: Int32, fps: Int, threshold: Double, quiet_ms: Double, target: String) {
        self.run_id = run_id; self.state = state; self.pid = pid; self.fps = fps
        self.seq = 0; self.frames_written = 0; self.frames_dropped = 0
        self.threshold = threshold; self.quiet_ms = quiet_ms; self.guard_live = false
        self.target = target; self.width = 0; self.height = 0; self.heartbeat_ts = now()
        self.takeover_events = 0
    }
}

/// `latest.json` — describes the frame `latest.jpg` currently holds.
public struct LatestFrame: Codable, Equatable, Sendable {
    public var seq: Int
    public var ts: Double
    public var diff: Double?
    public var file: String
    public init(seq: Int, ts: Double, diff: Double?, file: String) {
        self.seq = seq; self.ts = ts; self.diff = diff; self.file = file
    }
}

/// One `frames.jsonl` line.
public struct FrameLine: Codable, Equatable, Sendable {
    public var seq: Int
    public var ts: Double
    public var diff: Double?
    public var settled: Bool
    public var jpeg: Bool
    public init(seq: Int, ts: Double, diff: Double?, settled: Bool, jpeg: Bool) {
        self.seq = seq; self.ts = ts; self.diff = diff; self.settled = settled; self.jpeg = jpeg
    }
}

public struct ActivePointer: Codable, Equatable, Sendable {
    public var run_id: String
    public var run_dir: String
    public init(run_id: String, run_dir: String) { self.run_id = run_id; self.run_dir = run_dir }
}

public func now() -> Double { Date().timeIntervalSince1970 }

public struct RunPaths: Sendable {
    public let dir: URL
    public init(_ dir: URL) { self.dir = dir }
    public var control: URL { dir.appendingPathComponent("control.json") }
    public var status: URL { dir.appendingPathComponent("status.json") }
    public var held: URL { dir.appendingPathComponent("held.json") }
    public var frames: URL { dir.appendingPathComponent("frames", isDirectory: true) }
    public var framesLog: URL { dir.appendingPathComponent("frames.jsonl") }
    public var latestJPEG: URL { dir.appendingPathComponent("latest.jpg") }
    public var latestJSON: URL { dir.appendingPathComponent("latest.json") }
    public var intents: URL { dir.appendingPathComponent("intents.jsonl") }
    public var actions: URL { dir.appendingPathComponent("actions.jsonl") }
    public var guardLog: URL { dir.appendingPathComponent("guard.jsonl") }
    public var daemonLog: URL { dir.appendingPathComponent("daemon.log") }
    public var inspect: URL { dir.appendingPathComponent("inspect", isDirectory: true) }
    public func frame(_ seq: Int) -> URL { frames.appendingPathComponent(String(format: "frame-%08d.jpg", seq)) }
}

public enum RunStore {
    public static var base: URL {
        if let o = ProcessInfo.processInfo.environment["CUASTREAM_HOME"], !o.isEmpty {
            return URL(fileURLWithPath: o, isDirectory: true)
        }
        let lib = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/cuastream", isDirectory: true)
        return lib
    }
    public static var activePointer: URL { base.appendingPathComponent("active.json") }
    public static var hotkeyOverride: URL { base.appendingPathComponent("hotkeys.json") }

    public static func newRunID() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let r = String(format: "%04x", UInt16.random(in: 0...UInt16.max))
        return "\(f.string(from: Date()))-\(r)"
    }

    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    /// Atomic JSON write (temp + rename) so readers never see a torn file.
    public static func write<T: Encodable>(_ v: T, to url: URL) throws {
        let data = try encoder.encode(v)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString.prefix(8)).tmp")
        try data.write(to: tmp)
        if rename(tmp.path, url.path) != 0 {
            let err = errno
            try? FileManager.default.removeItem(at: tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }

    public static func read<T: Decodable>(_ t: T.Type, from url: URL) -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(t, from: d)
    }

    /// Append one JSON line (O_APPEND: atomic for small writes across processes).
    public static func appendLine<T: Encodable>(_ v: T, to url: URL) {
        guard var data = try? encoder.encode(v) else { return }
        data.append(0x0A)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        data.withUnsafeBytes { p in _ = Darwin.write(fd, p.baseAddress, p.count) }
    }

    public static func readLines<T: Decodable>(_ t: T.Type, from url: URL) -> [T] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        return d.split(separator: 0x0A).compactMap { try? dec.decode(t, from: Data($0)) }
    }

    public static func pidAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// The active run, if any: (pointer, paths).
    public static func active() -> (ActivePointer, RunPaths)? {
        guard let p = read(ActivePointer.self, from: activePointer) else { return nil }
        return (p, RunPaths(URL(fileURLWithPath: p.run_dir, isDirectory: true)))
    }

    /// True when the run's control state is live AND its daemon is alive.
    public static func isLive(_ paths: RunPaths) -> (Bool, ControlFile?, StatusFile?) {
        let c = read(ControlFile.self, from: paths.control)
        let s = read(StatusFile.self, from: paths.status)
        guard let c, c.state == .live, let s, pidAlive(s.pid) else { return (false, c, s) }
        return (true, c, s)
    }
}
