import Carbon.HIToolbox
import CoreGraphics
import CUAStreamCore
import Darwin
import Foundation

/// The guard (SPEC §3.1/§5): a session-level CGEventTap that attributes every
/// keyboard/mouse event and fires STOP (Esc×2) or TAKEOVER (foreign input).
/// Events are always passed through unmodified, except doctor self-test events
/// (userData = selfTestMarker), which are swallowed after being observed.
///
/// Threading (fix 2026-12-18, regression): the tap is serviced on its
/// OWN thread and run loop, and actions are handed to the main queue AFTER the
/// callback has returned the event. Before this, the callback ran
/// RunEngine.end() synchronously — capture stop (up to 3 s) then exit(0) — so
/// the triggering event was never returned and the human's click/keys queued
/// behind it died with the process. Never do blocking work in the callback.
final class Guard {
    let paths: RunPaths?
    private(set) var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?
    private(set) var core = GuardCore()
    private let armedLock = NSLock()
    private var _armed = false
    /// Read on the tap thread, written on main.
    var armed: Bool {
        get { armedLock.lock(); defer { armedLock.unlock() }; return _armed }
        set { armedLock.lock(); _armed = newValue; armedLock.unlock() }
    }
    private var _shuttingDown = false
    private var shuttingDown: Bool {
        get { armedLock.lock(); defer { armedLock.unlock() }; return _shuttingDown }
        set { armedLock.lock(); _shuttingDown = newValue; armedLock.unlock() }
    }
    /// Delivered on the MAIN queue, after the triggering event was passed through.
    var onAction: ((GuardAction, [String: Any]) -> Void)?
    /// Called on the TAP thread the moment an action fires, before the event is
    /// returned. Must be cheap and non-blocking (the run engine flips control.json
    /// so `do` refuses at once, independent of how busy the main thread is).
    var onFlip: ((GuardAction, Double) -> Void)?
    /// Doctor self-test hook: called (on main) for every selftest-marked event observed.
    var onSelfTest: ((GuardAction?) -> Void)?

    // Incremental intents.jsonl reader.
    private var intentOffset: UInt64 = 0
    private var intentRecords: [IntentRecord] = []
    private var windows: [IntentWindow] = []
    let config = GuardConfig.load(path: RunStore.base.appendingPathComponent("guard.json").path)
    private var nameCache: [Int32: String] = [:]
    private(set) var ignoredEvents = 0
    private var lastChain: [Int32]?

    /// false (every run): LISTEN-ONLY tap — the WindowServer never waits on this
    /// callback, so the guard cannot delay or drop input by construction.
    /// true: filtering tap, used only by the doctor's Esc self-test, the one
    /// place events are swallowed (its own synthetic Esc pair).
    let filtering: Bool

    init(paths: RunPaths?, filtering: Bool = false) {
        self.paths = paths
        self.filtering = filtering
    }

    static let mask: CGEventMask = {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown, .leftMouseUp,
                                    .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
                                    .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        return types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
    }()

    /// Create the tap on a dedicated thread (listen-only unless `filtering`), so
    /// a busy or blocked main thread can never delay or drop input. Returns false
    /// if TCC refuses.
    func install() -> Bool {
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: filtering ? .defaultTap : .listenOnly,
                                        eventsOfInterest: Guard.mask, callback: guardCallback, userInfo: me) else { return false }
        tap = t
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        source = src
        let ready = DispatchSemaphore(value: 0)
        let th = Thread { [weak self] in
            let rl = CFRunLoopGetCurrent()
            self?.tapRunLoop = rl
            CFRunLoopAddSource(rl, src, .commonModes)
            CGEvent.tapEnable(tap: t, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        th.name = "cuastream.guard.tap"
        th.qualityOfService = .userInteractive
        tapThread = th
        th.start()
        ready.wait()
        return true
    }

    /// Disable the tap, keep its thread answering for `grace` seconds so any
    /// event already routed to it is returned (passed through, never dropped),
    /// then tear the thread down. Safe to call more than once.
    func uninstall(grace: TimeInterval = 0.15) {
        armed = false
        guard let t = tap else { return }
        shuttingDown = true
        CGEvent.tapEnable(tap: t, enable: false)
        if grace > 0 { Thread.sleep(forTimeInterval: grace) }
        if let rl = tapRunLoop {
            if let s = source { CFRunLoopRemoveSource(rl, s, .commonModes) }
            CFRunLoopStop(rl)
        }
        CFMachPortInvalidate(t)
        tap = nil
        source = nil
        tapRunLoop = nil
        tapThread = nil
    }

    var isLive: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    static var secureInputActive: Bool { IsSecureEventInputEnabled() }

    private func refreshIntents() {
        guard let p = paths, let fh = try? FileHandle(forReadingFrom: p.intents) else { return }
        defer { try? fh.close() }
        guard (try? fh.seek(toOffset: intentOffset)) != nil, let data = try? fh.readToEnd(), !data.isEmpty else { return }
        // Only consume complete lines.
        guard let lastNL = data.lastIndex(of: 0x0A) else { return }
        let chunk = data[data.startIndex...lastNL]
        intentOffset += UInt64(chunk.count)
        let dec = JSONDecoder()
        for line in chunk.split(separator: 0x0A) {
            if let r = try? dec.decode(IntentRecord.self, from: Data(line)) { intentRecords.append(r) }
        }
        // Keep the fold small: drop windows closed more than 60 s ago.
        let cutoff = now() - 60
        windows = foldIntents(intentRecords).values.filter { ($0.end ?? $0.start + Attribution.maxOpenWindow) > cutoff }
        if intentRecords.count > 2000 {
            let keep = Set(windows.map { $0.id })
            intentRecords = intentRecords.filter { keep.contains($0.id) }
        }
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool /* swallow */ {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Our own uninstall() disable arrives here as tapDisabledByUserInput:
            // never re-arm a tap that is being torn down.
            if shuttingDown { return false }
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            log(["guard": "tap_reenabled", "why": type == .tapDisabledByTimeout ? "timeout" : "user_input"])
            return false
        }
        let ud = event.getIntegerValueField(.eventSourceUserData)
        let isSelfTest = ud == Attribution.selfTestMarker
        guard armed || isSelfTest else { return false }

        // Attribute by the EVENT's own time, not callback time: a busy run loop must
        // not push adapter events out of their intent window. Measured 2026-12-18:
        // CGEvent.timestamp is ns on CLOCK_UPTIME_RAW (≈6 ms behind the callback).
        let t = Guard.wallTime(of: event)
        let pid = Int32(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID))
        let kind: GuardEventKind
        switch type {
        case .keyDown: kind = .keyDown(keycode: event.getIntegerValueField(.keyboardEventKeycode))
        case .keyUp: kind = .keyUp(keycode: event.getIntegerValueField(.keyboardEventKeycode))
        case .flagsChanged: kind = .flagsChanged
        case .scrollWheel: kind = .scroll
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: kind = .mouse
        default: kind = .button
        }
        if ud != Attribution.marker, !isSelfTest, pid > 0, config.ignores(kind: kind, sourceName: processName(pid)) {
            ignoredEvents += 1
            return false
        }

        var verdict: Verdict
        lastChain = nil
        if ud == Attribution.marker {
            verdict = .adapter("marker")
        } else if isSelfTest {
            verdict = .foreign("selftest")
        } else {
            refreshIntents()
            let chain = (pid > 0 && !windows.isEmpty) ? Guard.ancestry(pid) : nil
            lastChain = chain
            verdict = classifyEvent(ts: t, now: now(), userData: ud, sourcePid: pid, chain: chain, windows: windows)
        }

        let outcome = core.tap(ts: t, kind: kind, verdict: verdict, selfTest: isSelfTest)
        let action = outcome.action
        if isSelfTest {
            if let cb = onSelfTest { DispatchQueue.main.async { cb(action) } }
            return outcome.disposition == .swallow
        }
        if verdict != .adapter("marker") || action != nil {
            log(["ts": t, "cb": now(), "type": Int(type.rawValue), "pid": Int(pid), "ud": Int(ud), "chain": (lastChain ?? []).map { Int($0) },
                 "verdict": verdict.isAdapter ? "adapter" : "foreign", "reason": verdict.reason,
                 "action": action.map { "\($0)" } ?? NSNull(), "passed": outcome.disposition == .pass])
        }
        if let a = action {
            // Stop attributing at once (later events pass with no work), and run
            // the STOP/TAKEOVER side effects only after this event is returned.
            armed = false
            onFlip?(a, t)
            let detail: [String: Any] = ["ts": t, "event_type": Int(type.rawValue), "pid": Int(pid), "reason": verdict.reason]
            if let cb = onAction { DispatchQueue.main.async { cb(a, detail) } }
        }
        return outcome.disposition == .swallow
    }

    private func log(_ d: [String: Any]) {
        guard let p = paths, let data = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]) else { return }
        var line = data
        line.append(0x0A)
        let fd = open(p.guardLog.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        line.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
        close(fd)
    }

    private func processName(_ pid: Int32) -> String? {
        if let n = nameCache[pid] { return n }
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        let n = String(cString: buf)
        nameCache[pid] = n
        return n
    }

    static func wallTime(of event: CGEvent) -> Double {
        let wall = now()
        let up = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let ev = event.timestamp
        guard ev > 0, ev <= up else { return wall }
        let lag = Double(up - ev) / 1e9
        return lag < 10 ? wall - lag : wall
    }

    /// pid followed by its ancestors (ppid chain). Count 1 = unresolved.
    static func ancestry(_ pid: Int32) -> [Int32] {
        var out = [pid]
        var p = pid
        for _ in 0..<10 {
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, p]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { break }
            let pp = info.kp_eproc.e_ppid
            guard pp > 1 else { break }
            out.append(pp)
            p = pp
        }
        return out
    }
}

private func guardCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let g = Unmanaged<Guard>.fromOpaque(refcon).takeUnretainedValue()
    if g.handle(type: type, event: event) { return nil }
    return Unmanaged.passUnretained(event)
}
