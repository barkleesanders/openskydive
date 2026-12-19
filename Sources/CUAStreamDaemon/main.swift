import AppKit
import ApplicationServices
import CoreGraphics
import CUAStreamCore
import Foundation
import ScreenCaptureKit

// CUAStream.app — the daemon (bundle id io.github.openskydive.cuastream). Holds the TCC
// grants under a stable team-signed identity. Launched by the `cuastream` CLI
// via LaunchServices (`open -n -g`) so it runs in the GUI session.
//
//   CUAStream run --run-dir DIR [--display N|--window ID] [--fps N] [--record FILE]
//                 [--threshold X] [--quiet-ms N] [--ring N]
//   CUAStream doctor --out FILE

setvbuf(stdout, nil, _IOLBF, 0)

struct Args {
    var mode = "run"
    var runDir: String?
    var display: UInt32?
    var window: UInt32?
    var fps = 12
    var record: String?
    var threshold = 0.002
    var quietMs = 400.0
    var ring = 300
    var out: String?
    /// Diagnostic: guard + indicator only, no capture (attribution testing in a
    /// context without Screen Recording). Not exposed by the CLI.
    var noCapture = false

    init(_ argv: [String]) {
        var a = argv.dropFirst()
        if let m = a.first, !m.hasPrefix("-") { mode = m; a = a.dropFirst() }
        var it = a.makeIterator()
        while let k = it.next() {
            switch k {
            case "--run-dir": runDir = it.next()
            case "--display": display = it.next().flatMap { UInt32($0) }
            case "--window": window = it.next().flatMap { UInt32($0) }
            case "--fps": fps = it.next().flatMap { Int($0) } ?? fps
            case "--record": record = it.next()
            case "--threshold": threshold = it.next().flatMap { Double($0) } ?? threshold
            case "--quiet-ms": quietMs = it.next().flatMap { Double($0) } ?? quietMs
            case "--ring": ring = it.next().flatMap { Int($0) } ?? ring
            case "--out": out = it.next()
            case "--no-capture": noCapture = true
            default: break // ignore LaunchServices noise (-psn_…, -NSDocumentRevisionsDebugMode …)
            }
        }
    }
}

let args = Args(CommandLine.arguments)

func tccState() -> (screen: Bool, ax: Bool, listen: Bool, post: Bool) {
    (CGPreflightScreenCaptureAccess(), AXIsProcessTrusted(), CGPreflightListenEventAccess(), CGPreflightPostEventAccess())
}

// MARK: - Run engine

final class RunEngine {
    let paths: RunPaths
    let runID: String
    var status: StatusFile
    let capture: CaptureEngine
    let guardTap: Guard
    let indicator = Indicator()
    var heartbeat: Timer?
    var ended = false
    var displayFrame: CGRect?
    var signalSources: [DispatchSourceSignal] = []

    init(dir: String) {
        paths = RunPaths(URL(fileURLWithPath: dir, isDirectory: true))
        runID = RunStore.read(ControlFile.self, from: paths.control)?.run_id ?? URL(fileURLWithPath: dir).lastPathComponent
        let fps = max(1, min(30, args.fps))
        let target = args.window.map { "window:\($0)" } ?? "display:\(args.display ?? CGMainDisplayID())"
        status = StatusFile(run_id: runID, state: .starting, pid: getpid(), fps: fps,
                            threshold: args.threshold, quiet_ms: args.quietMs, target: target)
        capture = CaptureEngine(paths: paths, cfg: .init(fps: fps, threshold: args.threshold, quietMs: args.quietMs, ring: max(1, args.ring)))
        guardTap = Guard(paths: paths)
    }

    func writeStatus() {
        let s = capture.snapshot()
        status.seq = s.seq
        status.frames_written = s.written
        status.frames_dropped = s.dropped
        status.diff = s.diff
        status.last_frame_ts = s.lastFrame
        status.last_activity_ts = s.lastActivity
        status.width = s.w
        status.height = s.h
        status.guard_live = !ended && guardTap.isLive
        status.guard_degraded = Guard.secureInputActive ? "secure_input" : nil
        status.heartbeat_ts = now()
        try? RunStore.write(status, to: paths.status)
    }

    func fail(_ error: String, missing: [String]? = nil, code: Int32) -> Never {
        status.state = .error
        status.error = error
        status.missing = missing
        status.heartbeat_ts = now()
        try? RunStore.write(status, to: paths.status)
        try? RunStore.write(ControlFile(run_id: runID, state: .error, reason: error), to: paths.control)
        indicator.hide()
        guardTap.uninstall()
        print("cuastream daemon: \(error)")
        exit(code)
    }

    func start() {
        try? FileManager.default.createDirectory(at: paths.dir, withIntermediateDirectories: true)
        writeStatus()
        let t = tccState()
        var missing: [String] = []
        if !t.screen && !args.noCapture { missing.append("screen_recording") }
        if !t.ax { missing.append("accessibility") }
        if !missing.isEmpty { fail("tcc_missing", missing: missing, code: 6) }

        guard guardTap.install() else { fail("tcc_missing", missing: ["accessibility (event tap refused)"], code: 6) }
        let rid = runID, controlPath = paths.control
        guardTap.onFlip = { action, _ in
            switch action {
            case .stop(let why): try? RunStore.write(ControlFile(run_id: rid, state: .stopped, reason: why), to: controlPath)
            case .takeover(let why): try? RunStore.write(ControlFile(run_id: rid, state: .taken_over, reason: why), to: controlPath)
            }
        }
        guardTap.onAction = { [weak self] action, detail in
            guard let self else { return }
            switch action {
            case .stop(let why): self.end(.stopped, reason: why, detail: detail)
            case .takeover(let why): self.end(.taken_over, reason: why, detail: detail)
            }
        }

        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in self?.end(.stopped, reason: "stop_command", detail: ["signal": Int(sig)]) }
            src.resume()
            signalSources.append(src)
        }

        capture.onFirstFrame = { [weak self] in DispatchQueue.main.async { self?.goLive() } }
        capture.onStreamError = { [weak self] err in
            DispatchQueue.main.async { self?.end(.error, reason: "stream_error: \(err.localizedDescription)", detail: [:]) }
        }

        if args.noCapture {
            status.target = "none (guard-only diagnostic)"
            DispatchQueue.main.async { self.goLive() }
        } else { Task { @MainActor in
            do {
                let (filter, w, h, _, frame) = try await CaptureEngine.filter(display: args.display, window: args.window)
                self.displayFrame = frame
                if let rec = args.record {
                    do {
                        self.capture.recorder = try Recorder(url: URL(fileURLWithPath: rec), width: w, height: h, fps: self.status.fps)
                        self.status.recording = rec
                    } catch {
                        self.fail("record_init_failed: \(error.localizedDescription)", code: 2)
                    }
                }
                try await self.capture.start(filter: filter, width: w, height: h)
            } catch {
                let ns = error as NSError
                // SCStreamError.userDeclined (-3801) = Screen Recording refused at stream start.
                if ns.domain == SCStreamErrorDomain && ns.code == -3801 {
                    self.fail("tcc_missing", missing: ["screen_recording (stream declined)"], code: 6)
                }
                self.fail("capture_start_failed: \(error.localizedDescription)", code: 2)
            }
        } }

        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.writeStatus() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.status.state == .starting else { return }
            self.fail("no_first_frame_within_15s", code: 2)
        }
    }

    func goLive() {
        guard !ended, status.state == .starting else { return }
        guard guardTap.isLive else { fail("guard_not_live", code: 2) }
        guardTap.armed = true
        indicator.show(onDisplayFrame: args.window == nil ? displayFrame : nil)
        status.state = .live
        try? RunStore.write(ControlFile(run_id: runID, state: .live, reason: "first_frame+guard_live"), to: paths.control)
        writeStatus()
    }

    /// STOP / TAKEOVER / stop command: flip control state first (so `do` refuses),
    /// force-release held input, hide the indicator, then tear down and exit.
    func end(_ state: RunState, reason: String, detail: [String: Any]) {
        guard !ended else { return }
        ended = true
        guardTap.armed = false
        let flipTs = now()
        try? RunStore.write(ControlFile(run_id: runID, state: state, reason: reason, ts: flipTs), to: paths.control)

        var held = RunStore.read(HeldState.self, from: paths.held) ?? HeldState()
        let released = MarkedPoster.releaseAll(&held)
        try? RunStore.write(held, to: paths.held)

        indicator.hide()
        guardTap.uninstall()
        heartbeat?.invalidate()

        var endRec: [String: Any] = ["event": "run_end", "state": state.rawValue, "reason": reason, "flip_ts": flipTs,
                                     "released": released, "indicator_visible": indicator.visible]
        for (k, v) in detail { endRec["trigger_\(k)"] = v }

        let sema = DispatchSemaphore(value: 0)
        Task.detached { [capture] in
            await capture.stop()
            sema.signal()
        }
        _ = sema.wait(timeout: .now() + 3)
        if let r = capture.recorder { endRec["recording"] = r.finish() }

        status.state = state
        status.error = state == .error ? reason : nil
        writeStatus()
        if let d = try? JSONSerialization.data(withJSONObject: endRec, options: [.sortedKeys]) {
            var line = d
            line.append(0x0A)
            if let fh = try? FileHandle(forWritingTo: paths.guardLog) {
                fh.seekToEndOfFile(); fh.write(line); try? fh.close()
            } else {
                try? line.write(to: paths.guardLog)
            }
        }
        exit(state == .error ? 2 : 0)
    }
}

// MARK: - Doctor (positive control, run inside the app's own TCC identity)

@MainActor
func runDoctor(out: String) async {
    let t = tccState()
    var r: [String: Any] = [
        "bundle_id": Bundle.main.bundleIdentifier ?? "?",
        "bundle_path": Bundle.main.bundlePath,
        "pid": Int(getpid()),
        "screen_capture_preflight": t.screen,
        "accessibility_trusted": t.ax,
        "listen_event_preflight": t.listen,
        "post_event_preflight": t.post,
        "secure_input_active": Guard.secureInputActive,
    ]
    if t.screen {
        r["capture_probe"] = await CaptureProbe().run(seconds: 1.0)
    } else {
        r["capture_probe"] = ["ran": false, "skipped": "screen recording not granted"]
    }
    if t.ax {
        let g = Guard(paths: nil, filtering: true)
        if g.install() {
            var observed = 0
            var fired: GuardAction?
            g.onSelfTest = { a in observed += 1; if let a { fired = a } }
            // Synthetic Esc pair marked as self-test: the guard treats it as foreign
            // input (Esc×2 → STOP) and swallows it, so no app ever receives Esc.
            for _ in 0..<2 {
                _ = MarkedPoster.key("esc", down: true, heldFlags: 0, userData: Attribution.selfTestMarker)
                _ = MarkedPoster.key("esc", down: false, heldFlags: 0, userData: Attribution.selfTestMarker)
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            let deadline = Date().addingTimeInterval(1.5)
            while fired == nil && Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
            g.uninstall()
            r["tap_selftest"] = ["ran": true, "events_observed": observed, "fired": fired.map { "\($0)" } ?? NSNull(),
                                 "ok": fired == .stop("esc_x2")]
        } else {
            r["tap_selftest"] = ["ran": true, "ok": false, "error": "CGEventTapCreate refused"]
        }
    } else {
        r["tap_selftest"] = ["ran": false, "skipped": "accessibility not granted"]
    }
    r["tap_passthrough"] = t.ax ? await passThroughProbe() : ["ran": false, "skipped": "accessibility not granted"]
    if let d = try? JSONSerialization.data(withJSONObject: r, options: [.sortedKeys, .prettyPrinted]) {
        try? d.write(to: URL(fileURLWithPath: out))
    }
    exit(0)
}

/// Doctor positive control for input DELIVERY through the real OS tap path
/// (added 2026-12-18: the Esc self-test only proved the guard
/// observes and fires, never that a foreign event survives the takeover).
/// An armed guard sees a probe mouseMoved (at the current cursor — no visible
/// effect), classifies it foreign, fires TAKEOVER, and must still pass it on:
/// a listen-only tap appended at the TAIL of the session chain must observe it.
@MainActor
func passThroughProbe() async -> [String: Any] {
    PassProbe.seen = 0
    let mask = CGEventMask(1) << CGEventType.mouseMoved.rawValue
    guard let tail = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                       eventsOfInterest: mask, callback: passProbeTailCallback, userInfo: nil) else {
        return ["ran": true, "ok": false, "error": "tail listen tap refused"]
    }
    let tailSrc = CFMachPortCreateRunLoopSource(nil, tail, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), tailSrc, .commonModes)
    CGEvent.tapEnable(tap: tail, enable: true)
    defer {
        CGEvent.tapEnable(tap: tail, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), tailSrc, .commonModes)
        CFMachPortInvalidate(tail)
    }

    let g = Guard(paths: nil)
    guard g.install() else { return ["ran": true, "ok": false, "error": "CGEventTapCreate refused"] }
    var fired: GuardAction?
    g.onAction = { a, _ in if fired == nil { fired = a } }
    g.armed = true
    let posted: Bool = {
        let p = CGEvent(source: nil)?.location ?? .zero
        guard let src = CGEventSource(stateID: .hidSystemState) else { return false }
        src.userData = Attribution.passProbeMarker
        guard let e = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
        else { return false }
        e.post(tap: .cghidEventTap)
        return true
    }()
    let deadline = Date().addingTimeInterval(1.5)
    while (fired == nil || PassProbe.seen == 0) && Date() < deadline { try? await Task.sleep(nanoseconds: 25_000_000) }
    g.uninstall()
    let takeover: Bool = { if case .takeover = fired { return true }; return false }()
    return ["ran": true, "posted": posted, "fired": fired.map { "\($0)" } ?? NSNull(),
            "delivered_downstream": PassProbe.seen, "ok": posted && takeover && PassProbe.seen > 0]
}

enum PassProbe { nonisolated(unsafe) static var seen = 0 }

private func passProbeTailCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                   refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .mouseMoved, event.getIntegerValueField(.eventSourceUserData) == Attribution.passProbeMarker {
        PassProbe.seen += 1
    }
    return Unmanaged.passUnretained(event)
}

// MARK: - Main

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

var engine: RunEngine?
switch args.mode {
case "doctor":
    guard let out = args.out else { print("doctor requires --out FILE"); exit(2) }
    Task { @MainActor in await runDoctor(out: out) }
case "run":
    guard let dir = args.runDir else { print("run requires --run-dir DIR"); exit(2) }
    engine = RunEngine(dir: dir)
    DispatchQueue.main.async { engine?.start() }
default:
    print("usage: CUAStream run --run-dir DIR [...] | CUAStream doctor --out FILE")
    exit(2)
}
app.run()
