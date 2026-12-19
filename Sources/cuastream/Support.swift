import CoreGraphics
import CUAStreamCore
import Foundation

// Exit codes (SPEC §3.2): 0 ok · 1 settle timeout · 2 usage/internal ·
// 3 another run is live · 6 TCC missing · 8 not live (do refused, posted nothing).
enum Exit {
    static let ok: Int32 = 0
    static let settleTimeout: Int32 = 1
    static let usage: Int32 = 2
    static let busy: Int32 = 3
    static let tcc: Int32 = 6
    static let notLive: Int32 = 8
}

func emit(_ obj: [String: Any]) {
    let clean = obj.mapValues { $0 is NSNull ? NSNull() : $0 }
    if let d = try? JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys]),
       let s = String(data: d, encoding: .utf8) {
        print(s)
    }
}

func fail(_ code: Int32, _ error: String, _ extra: [String: Any] = [:]) -> Never {
    var o: [String: Any] = ["ok": false, "error": error, "exit": Int(code)]
    for (k, v) in extra { o[k] = v }
    emit(o)
    exit(code)
}

struct ProcResult {
    var code: Int32
    var stdout: String
    var stderr: String
    var ms: Double
}

/// Run a process to completion with a timeout (killed on expiry → code 124).
@discardableResult
func run(_ path: String, _ args: [String], timeout: Double = 30, env: [String: String]? = nil) -> ProcResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    if let env { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    p.standardInput = FileHandle.nullDevice
    let t0 = Date()
    do { try p.run() } catch {
        return ProcResult(code: 127, stdout: "", stderr: "\(error)", ms: 0)
    }
    var outData = Data(), errData = Data()
    let g = DispatchGroup()
    g.enter(); DispatchQueue.global().async { outData = out.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    g.enter(); DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline { usleep(5_000) }
    var code: Int32
    if p.isRunning {
        p.terminate()
        usleep(200_000)
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        code = 124
    } else {
        code = p.terminationStatus
    }
    _ = g.wait(timeout: .now() + 2)
    return ProcResult(code: code, stdout: String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                      stderr: String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                      ms: Date().timeIntervalSince(t0) * 1000)
}

enum Env {
    /// The `cua` CLI the adapter drives: $CUASTREAM_CUA, else ~/.local/bin/cua, else the
    /// cua-compat shim bundled next to this CLI (Contents/Helpers/cua-compat).
    static var cua: String {
        if let o = ProcessInfo.processInfo.environment["CUASTREAM_CUA"], !o.isEmpty { return o }
        let env = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        let home = env ?? FileManager.default.homeDirectoryForCurrentUser
        let user = home.appendingPathComponent(".local/bin/cua").path
        if FileManager.default.isExecutableFile(atPath: user) { return user }
        if let shim = bundledCompat { return shim }
        return user
    }

    static var bundledCompat: String? {
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let exe = (Bundle.main.executableURL ?? me).resolvingSymlinksInPath()
        let p = exe.deletingLastPathComponent().appendingPathComponent("cua-compat").path
        return FileManager.default.isExecutableFile(atPath: p) ? p : nil
    }

    static var cuaIsCompat: Bool { bundledCompat.map { $0 == cua } ?? false }

    static var cliclick: String? {
        for p in ["/opt/homebrew/bin/cliclick", "/usr/local/bin/cliclick"] where FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        return nil
    }

    /// CUAStream.app: $CUASTREAM_APP, else the app this CLI lives in
    /// (Contents/Helpers/cuastream), else ~/Applications, else the build dir.
    static var app: String? {
        let fm = FileManager.default
        if let o = ProcessInfo.processInfo.environment["CUASTREAM_APP"], !o.isEmpty { return o }
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let exe = (Bundle.main.executableURL ?? me).resolvingSymlinksInPath()
        let inApp = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if inApp.pathExtension == "app" { return inApp.path }
        let home = fm.homeDirectoryForCurrentUser
        for c in [home.appendingPathComponent("Applications/CUAStream.app"),
                  exe.deletingLastPathComponent().appendingPathComponent("CUAStream.app")] where fm.fileExists(atPath: c.path) {
            return c.path
        }
        return nil
    }

    static var textPaceMs: Int {
        Int(ProcessInfo.processInfo.environment["CUASTREAM_TEXT_PACE_MS"] ?? "") ?? 0
    }
}

/// Resolve `--display N`: an index into the active display list (as `cua displays`
/// prints), or a CGDirectDisplayID.
func resolveDisplay(_ n: UInt32) -> UInt32 {
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &ids, &count)
    if Int(n) < ids.count { return ids[Int(n)] }
    return n
}

/// The run a command operates on: --run-dir override, $CUASTREAM_RUN_DIR, else active.json.
func currentRun(_ override: String?) -> RunPaths? {
    if let o = override ?? ProcessInfo.processInfo.environment["CUASTREAM_RUN_DIR"], !o.isEmpty {
        return RunPaths(URL(fileURLWithPath: o, isDirectory: true))
    }
    return RunStore.active()?.1
}

/// Pull `--flag value` / `--flag` options out of argv.
struct Flags {
    var values: [String: String] = [:]
    var bools: Set<String> = []
    var rest: [String] = []

    init(_ argv: [String], valued: Set<String>, boolean: Set<String>) throws {
        var i = 0
        while i < argv.count {
            let a = argv[i]
            if valued.contains(a) {
                guard i + 1 < argv.count else { throw ParseError("\(a) needs a value") }
                values[a] = argv[i + 1]
                i += 2
            } else if boolean.contains(a) {
                bools.insert(a)
                i += 1
            } else if a.hasPrefix("--") {
                throw ParseError("unknown flag \(a)")
            } else {
                rest.append(a)
                i += 1
            }
        }
    }
}
