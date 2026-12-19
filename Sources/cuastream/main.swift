import CoreGraphics
import CUAStreamCore
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
cuastream — Skydive-style streaming computer use over cua (SPEC.md v1.0)

  cuastream start [--display N | --window ID] [--fps N] [--record FILE] [--run-dir DIR]
                  [--threshold X] [--quiet-ms N] [--json]
  cuastream frame [--out PATH] [--wait-settled MS] [--json]
  cuastream do <command> [args...]          (see `cuastream commands`)
  cuastream status [--json]
  cuastream stop [--keep]
  cuastream doctor [--json]
  cuastream commands

Exit codes: 0 ok · 1 settle timeout · 2 usage/internal · 3 another run is live ·
            6 TCC grant missing · 8 run not live (do refused, nothing posted)
Env: CUASTREAM_APP, CUASTREAM_CUA, CUASTREAM_RUN_DIR, CUASTREAM_HOME, CUASTREAM_TEXT_PACE_MS
"""

let argv = Array(CommandLine.arguments.dropFirst())
guard let sub = argv.first else { print(usage); exit(Exit.usage) }
let rest = Array(argv.dropFirst())

func loadHotkeys() -> HotkeyTable {
    let (t, warn) = HotkeyTable.load(overridePath: RunStore.hotkeyOverride.path)
    if let warn { FileHandle.standardError.write(Data((warn + "\n").utf8)) }
    return t
}

// MARK: start

func cmdStart(_ a: [String]) -> Never {
    let f: Flags
    do {
        f = try Flags(a, valued: ["--display", "--window", "--fps", "--record", "--run-dir", "--threshold", "--quiet-ms"], boolean: ["--json"])
    } catch { fail(Exit.usage, "\(error)") }
    guard f.rest.isEmpty else { fail(Exit.usage, "unexpected arguments: \(f.rest)") }
    if f.values["--display"] != nil && f.values["--window"] != nil { fail(Exit.usage, "--display and --window are exclusive") }

    if let (ptr, paths) = RunStore.active(), RunStore.isLive(paths).0 || {
        let c = RunStore.read(ControlFile.self, from: paths.control)
        let s = RunStore.read(StatusFile.self, from: paths.status)
        return c?.state == .starting && s.map { RunStore.pidAlive($0.pid) } == true
    }() {
        fail(Exit.busy, "another run is live", ["run_id": ptr.run_id, "run_dir": ptr.run_dir])
    }
    guard let app = Env.app else { fail(Exit.usage, "CUAStream.app not found (set CUASTREAM_APP or run `make install`)") }

    let id = RunStore.newRunID()
    let dir = f.values["--run-dir"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? RunStore.base.appendingPathComponent("run-\(id)", isDirectory: true)
    let paths = RunPaths(dir)
    do {
        try FileManager.default.createDirectory(at: paths.frames, withIntermediateDirectories: true)
        try RunStore.write(ControlFile(run_id: id, state: .starting), to: paths.control)
        try RunStore.write(HeldState(), to: paths.held)
        try RunStore.write(ActivePointer(run_id: id, run_dir: dir.path), to: RunStore.activePointer)
    } catch { fail(Exit.usage, "cannot create run dir \(dir.path): \(error)") }

    var dargs = ["run", "--run-dir", dir.path]
    if let d = f.values["--display"] {
        guard let n = UInt32(d) else { fail(Exit.usage, "--display needs a number") }
        dargs += ["--display", String(resolveDisplay(n))]
    }
    if let w = f.values["--window"] {
        guard UInt32(w) != nil else { fail(Exit.usage, "--window needs a CGWindowID (cua windows)") }
        dargs += ["--window", w]
    }
    if let v = f.values["--fps"] {
        guard let n = Int(v), (1...30).contains(n) else { fail(Exit.usage, "--fps must be 1...30") }
        dargs += ["--fps", String(n)]
    }
    if let v = f.values["--record"] { dargs += ["--record", URL(fileURLWithPath: v).standardizedFileURL.path] }
    if let v = f.values["--threshold"] { dargs += ["--threshold", v] }
    if let v = f.values["--quiet-ms"] { dargs += ["--quiet-ms", v] }

    let o = run("/usr/bin/open", ["-n", "-g", "-a", app, "--stdout", paths.daemonLog.path, "--stderr", paths.daemonLog.path, "--args"] + dargs, timeout: 20)
    if o.code != 0 {
        try? FileManager.default.removeItem(at: RunStore.activePointer)
        fail(Exit.usage, "open failed (no GUI session?): \(o.stderr)", ["run_dir": dir.path])
    }

    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline {
        if let s = RunStore.read(StatusFile.self, from: paths.status) {
            if s.state == .error {
                try? FileManager.default.removeItem(at: RunStore.activePointer)
                if s.error == "tcc_missing" {
                    fail(Exit.tcc, "tcc_missing", ["missing": s.missing ?? [], "app": app, "run_dir": dir.path,
                                                    "fix": "run `cuastream doctor` for the exact System Settings panes"])
                }
                fail(Exit.usage, s.error ?? "daemon error", ["run_dir": dir.path])
            }
            if s.state == .live && s.seq >= 1 && s.guard_live {
                emit(["ok": true, "run_id": id, "run_dir": dir.path, "target": s.target, "pid": Int(s.pid),
                      "fps": s.fps, "width": s.width, "height": s.height, "recording": s.recording ?? NSNull()])
                exit(Exit.ok)
            }
        }
        usleep(50_000)
    }
    if let s = RunStore.read(StatusFile.self, from: paths.status), RunStore.pidAlive(s.pid) { kill(s.pid, SIGTERM) }
    try? FileManager.default.removeItem(at: RunStore.activePointer)
    fail(Exit.usage, "daemon did not go live within 20 s", ["run_dir": dir.path, "log": paths.daemonLog.path])
}

// MARK: frame

func cmdFrame(_ a: [String]) -> Never {
    let f: Flags
    do { f = try Flags(a, valued: ["--out", "--wait-settled", "--run-dir"], boolean: ["--json"]) } catch { fail(Exit.usage, "\(error)") }
    guard let paths = currentRun(f.values["--run-dir"]) else { fail(Exit.notLive, "no active run") }
    var waitMeta: [String: Any] = [:]
    var code = Exit.ok
    if let w = f.values["--wait-settled"] {
        guard let ms = Int(w), ms > 0 else { fail(Exit.usage, "--wait-settled needs MS > 0") }
        (code, waitMeta) = waitSettled(paths: paths, timeoutMs: ms)
        if code == Exit.notLive { fail(Exit.notLive, "run not live", waitMeta) }
    }
    guard let lf = RunStore.read(LatestFrame.self, from: paths.latestJSON) else { fail(Exit.usage, "no frame yet", ["run_dir": paths.dir.path]) }
    let st = RunStore.read(StatusFile.self, from: paths.status)
    let t = now()
    var path = paths.frames.appendingPathComponent(lf.file).path
    if let out = f.values["--out"] {
        let dst = URL(fileURLWithPath: out)
        try? FileManager.default.removeItem(at: dst)
        do { try FileManager.default.copyItem(at: paths.latestJPEG, to: dst) } catch { fail(Exit.usage, "copy failed: \(error)") }
        path = dst.path
    }
    let settledNow = st.map { SettledDetector.settled(lastActivity: $0.last_activity_ts, now: t, since: nil, quietMs: $0.quiet_ms) } ?? false
    var o: [String: Any] = ["seq": lf.seq, "ts": lf.ts, "age_ms": Int((t - lf.ts) * 1000), "settled": (waitMeta["settled"] as? Bool) ?? settledNow,
                            "diff": lf.diff ?? NSNull(), "path": path]
    if !waitMeta.isEmpty { o["wait"] = waitMeta }
    emit(o)
    exit(code)
}

// MARK: do

func cmdDo(_ a: [String]) -> Never {
    var a = a
    var runDir: String?
    if a.first == "--run-dir", a.count >= 2 { runDir = a[1]; a.removeFirst(2) }
    let table = loadHotkeys()
    // hangup = stop, regardless of state.
    if a.first?.lowercased() == "hangup" && a.count == 1 { cmdStop([]) }

    guard let paths = currentRun(runDir) else { fail(Exit.notLive, "no active run (posted nothing)") }
    let (isLive, c, _) = RunStore.isLive(paths)
    guard isLive else {
        RunStore.appendLine(["ts": "\(now())", "refused": a.joined(separator: " "), "state": c?.state.rawValue ?? "?"], to: paths.actions)
        fail(Exit.notLive, "run not live (posted nothing)", ["state": c?.state.rawValue ?? "unknown", "reason": c?.reason ?? NSNull()])
    }
    let cmd: AdapterCommand
    do { cmd = try CommandParser.parse(a, hotkeys: table) } catch { fail(Exit.usage, "\(error)", ["input": a]) }

    var adapter = Adapter(paths: paths, hotkeys: table)
    let t0 = now()
    let (code, extra) = adapter.execute(cmd)
    let t1 = now()
    var o: [String: Any] = ["ok": code == 0, "cmd": cmd.verb, "exit": Int(code), "ms": Int((t1 - t0) * 1000), "steps": adapter.steps]
    for (k, v) in extra { o[k] = v }
    if code == Exit.notLive { o["error"] = "run stopped during command" }
    let rec: [String: String] = ["ts": String(t0), "end": String(t1), "cmd": a.joined(separator: " "), "exit": String(code), "pid": String(getpid())]
    RunStore.appendLine(rec, to: paths.actions)
    emit(o)
    exit(code)
}

// MARK: status

func cmdStatus(_ a: [String]) -> Never {
    let f: Flags
    do { f = try Flags(a, valued: ["--run-dir"], boolean: ["--json"]) } catch { fail(Exit.usage, "\(error)") }
    guard let paths = currentRun(f.values["--run-dir"]) else { emit(["state": "none"]); exit(Exit.ok) }
    let c = RunStore.read(ControlFile.self, from: paths.control)
    let s = RunStore.read(StatusFile.self, from: paths.status)
    let h = RunStore.read(HeldState.self, from: paths.held) ?? HeldState()
    let t = now()
    let alive = s.map { RunStore.pidAlive($0.pid) } ?? false
    var o: [String: Any] = [
        "run_id": c?.run_id ?? NSNull(), "run_dir": paths.dir.path,
        "state": c?.state.rawValue ?? "unknown", "reason": c?.reason ?? NSNull(),
        "pid": s.map { Int($0.pid) } ?? NSNull(), "daemon_alive": alive,
        "held": h.all,
    ]
    if let s {
        o["fps"] = s.fps
        o["seq"] = s.seq
        o["frames_written"] = s.frames_written
        o["frames_dropped"] = s.frames_dropped
        o["diff"] = s.diff ?? NSNull()
        o["settled"] = alive && SettledDetector.settled(lastActivity: s.last_activity_ts, now: t, since: nil, quietMs: s.quiet_ms)
        o["guard_live"] = alive && s.guard_live
        o["guard_degraded"] = s.guard_degraded ?? NSNull()
        o["target"] = s.target
        o["heartbeat_age_ms"] = Int((t - s.heartbeat_ts) * 1000)
        o["recording"] = s.recording ?? NSNull()
        if let e = s.error { o["error"] = e }
        if let m = s.missing { o["missing"] = m }
    }
    emit(o)
    exit(Exit.ok)
}

// MARK: stop

func cmdStop(_ a: [String]) -> Never {
    let f: Flags
    do { f = try Flags(a, valued: ["--run-dir"], boolean: ["--keep", "--json"]) } catch { fail(Exit.usage, "\(error)") }
    guard let paths = currentRun(f.values["--run-dir"]) else { emit(["ok": true, "state": "none"]); exit(Exit.ok) }
    let s = RunStore.read(StatusFile.self, from: paths.status)
    var how = "already_ended"
    if let s, RunStore.pidAlive(s.pid) {
        kill(s.pid, SIGTERM)
        let deadline = Date().addingTimeInterval(8)
        while RunStore.pidAlive(s.pid) && Date() < deadline { usleep(50_000) }
        if RunStore.pidAlive(s.pid) { kill(s.pid, SIGKILL); how = "killed" } else { how = "daemon_stopped" }
    }
    // Belt and braces: anything still recorded as held is released from here.
    var held = RunStore.read(HeldState.self, from: paths.held) ?? HeldState()
    let released = MarkedPoster.releaseAll(&held)
    try? RunStore.write(held, to: paths.held)
    if let c = RunStore.read(ControlFile.self, from: paths.control), c.state == .live || c.state == .starting {
        try? RunStore.write(ControlFile(run_id: c.run_id, state: .stopped, reason: "stop_command"), to: paths.control)
    }
    let c = RunStore.read(ControlFile.self, from: paths.control)
    var deleted = 0
    if !f.bools.contains("--keep") {
        let fm = FileManager.default
        deleted = (try? fm.contentsOfDirectory(atPath: paths.frames.path).count) ?? 0
        try? fm.removeItem(at: paths.frames)
        try? fm.removeItem(at: paths.latestJPEG)
        try? fm.removeItem(at: paths.latestJSON)
        try? fm.removeItem(at: paths.inspect)
    }
    if let (ptr, _) = RunStore.active(), ptr.run_dir == paths.dir.path {
        try? FileManager.default.removeItem(at: RunStore.activePointer)
    }
    emit(["ok": true, "how": how, "state": c?.state.rawValue ?? "unknown", "reason": c?.reason ?? NSNull(),
          "released_by_cli": released, "frames_deleted": deleted, "kept": f.bools.contains("--keep"), "run_dir": paths.dir.path])
    exit(Exit.ok)
}

// MARK: commands

func cmdCommands() -> Never {
    let t = loadHotkeys()
    print("""
    cuastream do — one command per call (coordinates are screen POINTS)

      move X,Y [fastest|balanced|deliberate]   cua move X Y (balanced = 4-step glide, deliberate = 10)
      click [X,Y] [left|right|middle] [--global]
                                               left: cua click · right: cua rclick · middle: marked CGEvent
                                               (no point = current cursor; --global = cua's HID-tap mode)
      dblclick X,Y                             cua dblclick X Y
      drag X1,Y1 X2,Y2                         cua drag X1 Y1 X2 Y2
      scroll DY[,DX] [X,Y]                     cua scroll down|up|right|left |N| [x y]  (DY>0 down, DX>0 right)
      key NAME                                 cua key NAME (single character → cua type -- C)
      key_hold NAME                            marked CGEvent key/flags down; recorded in held.json
                                               (NAME: shift cmd alt ctrl fn, a-z 0-9, named keys, mouse_left|right|middle)
      key_release NAME                         marked CGEvent up; removed from held.json
      release_all                              release everything in held.json (reverse order); clears it
      text <string>                            cua type -- <string>  (CUASTREAM_TEXT_PACE_MS=40 → per-key pacing)
      hotkey <symbolic>                        table below (cua hotkey / cua key)
      sleep MS                                 local sleep; exit 8 if the run stopped meanwhile
      wait_settled [MS]                        block until UI quiet (default 1500 ms); exit 1 on timeout
      inspect                                  latest frame copy + `cua tree <front app>` snapshot paths
      hangup                                   = cuastream stop

    Symbolic hotkeys (data: built-in table + \(RunStore.hotkeyOverride.path)):
    """)
    for k in t.entries.keys.sorted() {
        let e = t.entries[k]!
        let steps = e.steps.map { "cua " + $0.joined(separator: " ") }.joined(separator: " ; ")
        print("  \(k.padding(toLength: 18, withPad: " ", startingAt: 0)) \(e.description.padding(toLength: 16, withPad: " ", startingAt: 0)) \(steps)")
    }
    exit(Exit.ok)
}

switch sub {
case "start": cmdStart(rest)
case "frame": cmdFrame(rest)
case "do": cmdDo(rest)
case "status": cmdStatus(rest)
case "stop": cmdStop(rest)
case "doctor": cmdDoctor(rest)
case "commands": cmdCommands()
case "-h", "--help", "help": print(usage); exit(Exit.ok)
default: print(usage); exit(Exit.usage)
}
