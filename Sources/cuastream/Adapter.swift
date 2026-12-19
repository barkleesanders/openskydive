import CoreGraphics
import CUAStreamCore
import Foundation

/// Executes one parsed command (SPEC §4) against cua/cliclick, inside an intent
/// window, re-checking live state before every input-posting step.
struct Adapter {
    let paths: RunPaths
    let hotkeys: HotkeyTable
    let intentBase = UUID().uuidString.prefix(8).lowercased()
    var intentSeq = 0
    var steps: [[String: Any]] = []

    init(paths: RunPaths, hotkeys: HotkeyTable) {
        self.paths = paths
        self.hotkeys = hotkeys
    }

    func live() -> Bool { RunStore.isLive(paths).0 }

    func intent(_ id: String, _ phase: String, _ kind: String) {
        RunStore.appendLine(IntentRecord(id: id, phase: phase, kind: kind, pid: getpid(), ts: now()), to: paths.intents)
    }

    /// Run cua inside its OWN intent window (open just before spawn, close just
    /// after exit). Per-invocation windows, not per-command: sleeps and pauses
    /// between glide/hotkey steps stay guarded (measured 2026-12-18: a
    /// command-wide window left a 3.2 s blind spot over a 10-step glide).
    mutating func cuaInWindow(_ args: [String]) -> ProcResult {
        intentSeq += 1
        let id = "\(intentBase)-\(intentSeq)"
        intent(id, "open", args.first ?? "cua")
        let r = run(Env.cua, args + ["--json"], timeout: 60)
        intent(id, "close", args.first ?? "cua")
        return r
    }

    /// One cua invocation (refuses if the run stopped meanwhile).
    mutating func cua(_ args: [String]) -> Int32 {
        guard live() else {
            steps.append(["cua": args, "skipped": "not_live"])
            return Exit.notLive
        }
        // cua's own typing guard (exit 7) stays in force as an independent layer.
        // Our marked hold/release events and system pointer noise advance the HID
        // idle clock without being cua's, so cua may back off right after them:
        // retry a refusal briefly (bounded). A real human is caught by our guard.
        var r = cuaInWindow(args)
        var retries = 0
        while r.code == 7 && retries < 3 && live() {
            usleep(300_000)
            retries += 1
            r = cuaInWindow(args)
        }
        var s: [String: Any] = ["cua": args, "exit": Int(r.code), "ms": Int(r.ms)]
        if retries > 0 { s["cua_guard_retries"] = retries }
        if !r.stdout.isEmpty { s["out"] = r.stdout.count > 2000 ? String(r.stdout.prefix(2000)) + "…" : r.stdout }
        if r.code != 0, !r.stderr.isEmpty { s["stderr"] = String(r.stderr.prefix(1000)) }
        steps.append(s)
        // Keep 8 unambiguous (= not live) for the caller.
        return r.code == Exit.notLive ? 9 : r.code
    }

    static func fmt(_ v: Double) -> String { String(Int(v.rounded())) }

    /// Complete a click whose button-up never reached the HID stream.
    /// Measured 2026-12-18 on the test machine: with a run live
    /// (ScreenCaptureKit capturing the 4K display), ~1 in 5-10 cliclick-posted
    /// clicks lose their mouseUp before ANY tap sees it — a listen-only
    /// kCGHIDEventTap observer saw 6 ups for 10 downs, the page got mousedown
    /// without mouseup (no click event, not even a miss), and the HID system
    /// state was left with the button DOWN after cua exited 0. Without a run, or
    /// with the guard alone (--no-capture), 0 of 36 were lost. The adapter
    /// therefore checks the HID button state after every cua click/drag; if the
    /// button is still down (and not one the adapter is deliberately holding),
    /// it posts the missing marked release at the same point.
    mutating func completeLostRelease(_ name: String, _ btn: CGMouseButton, at p: Point) {
        if (RunStore.read(HeldState.self, from: paths.held) ?? HeldState()).buttons.contains(name) { return }
        var down = CGEventSource.buttonState(.hidSystemState, button: btn)
        var waitedMs = 0
        while down && waitedMs < 60 {  // let an up that is merely in flight land first
            usleep(10_000)
            waitedMs += 10
            down = CGEventSource.buttonState(.hidSystemState, button: btn)
        }
        guard down else { return }
        // The posted release can be dropped by the same burst, so re-check and
        // retry (bounded). Always report what happened — never a silent miss.
        var attempts = 0
        while down && attempts < 3 && live() {
            attempts += 1
            _ = MarkedPoster.button(name, down: false, at: CGPoint(x: p.x, y: p.y))
            usleep(40_000)
            down = CGEventSource.buttonState(.hidSystemState, button: btn)
        }
        steps.append(["repaired_lost_release": name, "at": [p.x, p.y], "waited_ms": waitedMs,
                      "attempts": attempts, "released": !down])
    }

    /// Execute. Returns (exit code, extra result fields).
    mutating func execute(_ cmd: AdapterCommand, global: Bool = false) -> (Int32, [String: Any]) {
        var extra: [String: Any] = [:]
        let g = global ? ["--global"] : []

        switch cmd {
        case .move(let p, let speed):
            let from = MarkedPoster.cursor()
            let pts = CommandParser.glide(from: Point(Double(from.x), Double(from.y)), to: p, steps: speed.steps)
            for (i, q) in pts.enumerated() {
                let c = cua(["move", Adapter.fmt(q.x), Adapter.fmt(q.y)])
                if c != 0 { return (c, extra) }
                if i < pts.count - 1 { usleep(speed == .deliberate ? 30_000 : 20_000) }
            }
            return (0, extra)

        case .click(let p, let button, let globalFlag):
            let at = p ?? { let c = MarkedPoster.cursor(); return Point(Double(c.x), Double(c.y)) }()
            let gg = globalFlag ? ["--global"] : g
            switch button {
            case .left:
                let c = cua(["click", Adapter.fmt(at.x), Adapter.fmt(at.y)] + gg)
                if c == 0 { completeLostRelease("mouse_left", .left, at: at) }
                return (c, extra)
            case .right:
                let c = cua(["rclick", Adapter.fmt(at.x), Adapter.fmt(at.y)] + gg)
                if c == 0 { completeLostRelease("mouse_right", .right, at: at) }
                return (c, extra)
            case .middle:
                guard live() else { return (Exit.notLive, extra) }
                let pt = CGPoint(x: at.x, y: at.y)
                let ok = MarkedPoster.button("mouse_middle", down: true, at: pt) && MarkedPoster.button("mouse_middle", down: false, at: pt)
                steps.append(["marked": "middle_click", "at": [at.x, at.y], "ok": ok])
                return (ok ? 0 : 2, extra)
            }

        case .dblclick(let p):
            let c = cua(["dblclick", Adapter.fmt(p.x), Adapter.fmt(p.y)])
            if c == 0 { completeLostRelease("mouse_left", .left, at: p) }
            return (c, extra)

        case .drag(let a, let b):
            let c = cua(["drag", Adapter.fmt(a.x), Adapter.fmt(a.y), Adapter.fmt(b.x), Adapter.fmt(b.y)])
            if c == 0 { completeLostRelease("mouse_left", .left, at: b) }
            return (c, extra)

        case .scroll(let dy, let dx, let at):
            for (dir, amt) in CommandParser.scrollSteps(dy: dy, dx: dx) {
                var a = ["scroll", dir, String(amt)]
                if let at { a += [Adapter.fmt(at.x), Adapter.fmt(at.y)] }
                let c = cua(a)
                if c != 0 { return (c, extra) }
            }
            return (0, extra)

        case .key(let name):
            if name.count == 1 { return (cua(["type", "--", name]), extra) }
            return (cua(["key", name]), extra)

        case .keyHold(let name), .keyRelease(let name):
            let down: Bool
            if case .keyHold = cmd { down = true } else { down = false }
            guard live() else { return (Exit.notLive, extra) }
            var held = RunStore.read(HeldState.self, from: paths.held) ?? HeldState()
            let changed = down ? held.hold(name) : held.release(name)
            var ok = true
            if changed {
                if KeyNames.isMouseButton(name) {
                    ok = MarkedPoster.button(name, down: down)
                } else {
                    ok = MarkedPoster.key(name, down: down, heldFlags: held.modifierFlags)
                }
            }
            try? RunStore.write(held, to: paths.held)
            steps.append(["marked": down ? "hold" : "release", "name": name, "changed": changed, "ok": ok])
            extra["held"] = held.all
            return (ok ? 0 : 2, extra)

        case .releaseAll:
            var held = RunStore.read(HeldState.self, from: paths.held) ?? HeldState()
            let released = MarkedPoster.releaseAll(&held)
            try? RunStore.write(held, to: paths.held)
            steps.append(["marked": "release_all", "released": released])
            extra["released"] = released
            extra["held"] = held.all
            return (0, extra)

        case .text(let s):
            let pace = Env.textPaceMs
            if pace <= 0 { return (cua(["type", "--", s]), extra) }
            for ch in s {
                let c = cua(["type", "--", String(ch)])
                if c != 0 { return (c, extra) }
                usleep(useconds_t(pace * 1000))
            }
            return (0, extra)

        case .hotkey(let name):
            guard let spec = hotkeys.entries[name] else { return (2, ["error": "unknown hotkey"]) }
            for (i, st) in spec.steps.enumerated() {
                let c = cua(st)
                if c != 0 { return (c, extra) }
                if i < spec.steps.count - 1 { usleep(useconds_t((spec.pause_ms ?? 150) * 1000)) }
            }
            return (0, extra)

        case .sleep(let ms):
            let end = Date().addingTimeInterval(Double(ms) / 1000)
            while Date() < end {
                usleep(useconds_t(min(50_000, max(1_000, Int(end.timeIntervalSinceNow * 1e6)))))
            }
            if !live() { return (Exit.notLive, ["error": "run no longer live after sleep"]) }
            return (0, extra)

        case .waitSettled(let ms):
            let (code, meta) = waitSettled(paths: paths, timeoutMs: ms)
            return (code, meta)

        case .inspect:
            let dir = paths.inspect
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = String(format: "%.3f", now())
            var app: String?
            let front = run(Env.cua, ["front", "--json"], timeout: 10)
            if let d = front.stdout.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                app = o["app"] as? String
                extra["front"] = o
            }
            if let app {
                let treePath = dir.appendingPathComponent("tree-\(stamp).json").path
                let t = run(Env.cua, ["tree", app, "--out", treePath, "--json"], timeout: 30)
                extra["tree_path"] = FileManager.default.fileExists(atPath: treePath) ? treePath : NSNull()
                if t.code != 0 { extra["tree_exit"] = Int(t.code); extra["tree_error"] = String(t.stderr.prefix(500)) }
            } else {
                extra["tree_path"] = NSNull()
                extra["tree_error"] = "no frontmost app"
            }
            if let lf = RunStore.read(LatestFrame.self, from: paths.latestJSON) {
                let fp = paths.frames.appendingPathComponent(lf.file).path
                let keep = dir.appendingPathComponent("frame-\(stamp).jpg")
                try? FileManager.default.copyItem(at: paths.latestJPEG, to: keep)
                extra["frame_path"] = FileManager.default.fileExists(atPath: keep.path) ? keep.path : fp
                extra["frame_seq"] = lf.seq
            } else {
                extra["frame_path"] = NSNull()
            }
            return (0, extra)

        case .hangup:
            return (0, extra) // handled by the caller (= stop)
        }
    }
}

/// Block until the UI has been quiet for the run's quiet window, measured
/// from max(last activity, call start). Exit 1 on timeout, 8 if not live.
func waitSettled(paths: RunPaths, timeoutMs: Int) -> (Int32, [String: Any]) {
    let start = now()
    let deadline = start + Double(timeoutMs) / 1000
    var last: StatusFile?
    while true {
        let (isLive, _, st) = RunStore.isLive(paths)
        guard isLive, let st else {
            return (Exit.notLive, ["settled": false, "error": "run not live"])
        }
        last = st
        let t = now()
        let fresh = t - st.heartbeat_ts < 1.0
        if fresh && SettledDetector.settled(lastActivity: st.last_activity_ts, now: t, since: start, quietMs: st.quiet_ms) {
            return (0, ["settled": true, "waited_ms": Int((t - start) * 1000), "seq": st.seq, "diff": st.diff ?? NSNull()])
        }
        if t >= deadline { break }
        usleep(20_000)
    }
    return (Exit.settleTimeout, ["settled": false, "waited_ms": timeoutMs, "seq": last?.seq ?? 0,
                                 "diff": last?.diff ?? NSNull(), "last_activity_ts": last?.last_activity_ts ?? NSNull()])
}
