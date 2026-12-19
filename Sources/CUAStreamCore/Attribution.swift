import Foundation

/// Takeover attribution (SPEC §5). Spike result (PROGRESS.md, 2026-12-18):
/// - events the adapter posts itself carry `eventSourceUserData == marker`;
/// - cua/cliclick-posted events carry userData 0 and the poster's pid, and the
///   poster is usually gone before its parent chain can be read — so lineage
///   can only *veto* a window match, never attribute on its own;
/// - everything else is attributed through intent windows (±75 ms slack).
public enum Attribution {
    /// 'CUAS' — set on every CGEvent the adapter or daemon posts.
    public static let marker: Int64 = 0x4355_4153
    /// 'CUST' — doctor tap self-test events: treated as foreign, then swallowed.
    public static let selfTestMarker: Int64 = 0x4355_5354
    public static let slack: Double = 0.075
    /// An intent never closed (crashed `do`) stops counting after this long.
    public static let maxOpenWindow: Double = 30.0
}

/// One adapter intent: the span during which a `cuastream do` process is
/// posting input. Persisted as two JSONL records (open, then close).
public struct IntentRecord: Codable, Equatable, Sendable {
    public var id: String
    public var phase: String        // "open" | "close"
    public var kind: String         // command verb
    public var pid: Int32           // the `cuastream do` process
    public var ts: Double           // wall time of this record
    public init(id: String, phase: String, kind: String, pid: Int32, ts: Double) {
        self.id = id; self.phase = phase; self.kind = kind; self.pid = pid; self.ts = ts
    }
}

public struct IntentWindow: Equatable, Sendable {
    public var id: String
    public var kind: String
    public var pid: Int32
    public var start: Double
    public var end: Double?   // nil = still open

    public func contains(_ t: Double, now: Double, slack: Double = Attribution.slack) -> Bool {
        let hi = end ?? min(now, start + Attribution.maxOpenWindow)
        return t >= start - slack && t <= hi + slack
    }
}

/// Fold intent records into windows (order-independent per id).
public func foldIntents(_ records: [IntentRecord]) -> [String: IntentWindow] {
    var w: [String: IntentWindow] = [:]
    for r in records {
        if r.phase == "open" {
            if var e = w[r.id] { e.start = r.ts; w[r.id] = e }
            else { w[r.id] = IntentWindow(id: r.id, kind: r.kind, pid: r.pid, start: r.ts, end: nil) }
        } else {
            if var e = w[r.id] { e.end = r.ts; w[r.id] = e }
            else { w[r.id] = IntentWindow(id: r.id, kind: r.kind, pid: r.pid, start: r.ts, end: r.ts) }
        }
    }
    return w
}

public enum Verdict: Equatable, Sendable {
    case adapter(String)
    case foreign(String)
    public var isAdapter: Bool { if case .adapter = self { return true }; return false }
    public var reason: String {
        switch self { case .adapter(let r), .foreign(let r): return r }
    }
}

/// Classify one observed input event.
/// - `chain`: the poster's pid followed by its ancestors, if it could be
///   resolved (count >= 2), else nil/short (unresolved — no veto).
public func classifyEvent(ts: Double, now: Double, userData: Int64, sourcePid: Int32,
                          chain: [Int32]?, windows: [IntentWindow]) -> Verdict {
    if userData == Attribution.marker { return .adapter("marker") }
    if userData == Attribution.selfTestMarker { return .foreign("selftest") }
    let hits = windows.filter { $0.contains(ts, now: now) }
    if hits.isEmpty { return .foreign("outside_intent_window") }
    if sourcePid > 0, let c = chain, c.count >= 2 {
        let owners = Set(hits.map { $0.pid })
        if owners.isDisjoint(with: Set(c)) { return .foreign("lineage_veto") }
    }
    return .adapter("intent_window")
}

/// Input event kinds the guard cares about.
public enum GuardEventKind: Equatable, Sendable {
    case keyDown(keycode: Int64)
    case keyUp(keycode: Int64)
    case flagsChanged
    /// pointer motion (moved / dragged)
    case mouse
    /// button down/up
    case button
    case scroll
}

public enum GuardAction: Equatable, Sendable {
    case stop(String)
    case takeover(String)
}

/// The guard's decision core: Esc×2 → STOP; any other foreign event → TAKEOVER.
/// Foreign Esc presses are reserved for the Esc×2 gesture and never cause a
/// takeover on their own. Adapter-attributed events are ignored (the model
/// pressing Esc must not stop its own run).
public struct GuardCore: Equatable, Sendable {
    public var escWindow: Double = 0.700
    public private(set) var lastForeignEsc: Double?
    public private(set) var fired: GuardAction?

    public init(escWindow: Double = 0.700) { self.escWindow = escWindow }

    public mutating func handle(ts: Double, kind: GuardEventKind, verdict: Verdict) -> GuardAction? {
        if fired != nil { return nil }
        if verdict.isAdapter { return nil }
        switch kind {
        case .keyDown(let kc) where kc == KeyCodes.escKeycode:
            if let last = lastForeignEsc, ts - last <= escWindow, ts >= last {
                fired = .stop("esc_x2")
                return fired
            }
            lastForeignEsc = ts
            return nil
        case .keyUp(let kc) where kc == KeyCodes.escKeycode:
            return nil
        default:
            let what: String
            switch kind {
            case .keyDown(let kc): what = "keyDown kc=\(kc)"
            case .keyUp(let kc): what = "keyUp kc=\(kc)"
            case .flagsChanged: what = "flagsChanged"
            case .mouse: what = "mouse"
            case .button: what = "button"
            case .scroll: what = "scroll"
            }
            fired = .takeover("\(what) \(verdict.reason)")
            return fired
        }
    }

    /// The tap's full decision for one observed event: the state-machine action
    /// plus what happens to the EVENT itself. SPEC §3.1: the tap passes every
    /// event through unmodified — attributed, foreign, the takeover trigger and
    /// the Esc×2 pair alike. On TAKEOVER the human is taking over, so their input
    /// must be delivered, never swallowed (2026-12-18 regression). The
    /// only events removed are the doctor's own self-test events.
    /// The action is applied by the caller AFTER the event is returned; it must
    /// never run inside the tap callback (see Guard.handle).
    public mutating func tap(ts: Double, kind: GuardEventKind, verdict: Verdict, selfTest: Bool) -> TapOutcome {
        let action = handle(ts: ts, kind: kind, verdict: verdict)
        return TapOutcome(disposition: selfTest ? .swallow : .pass, action: action)
    }
}

public enum TapDisposition: Equatable, Sendable {
    case pass
    case swallow
}

public struct TapOutcome: Equatable, Sendable {
    public var disposition: TapDisposition
    public var action: GuardAction?
    public init(disposition: TapDisposition, action: GuardAction?) {
        self.disposition = disposition
        self.action = action
    }
}

extension Attribution {
    /// 'CUSP' — doctor pass-through probe: an unmarked-looking event the guard
    /// must classify as foreign, fire TAKEOVER on, and still deliver downstream.
    public static let passProbeMarker: Int64 = 0x4355_5350
}

/// Guard configuration (data: `<cuastream home>/guard.json`, merged over defaults).
/// `ignore_pointer_sources`: process names whose *pointer-motion* events are not
/// human input. Measured 2026-12-18 on the test machine: VoiceOver (mouse-follows-VO-cursor)
/// posts mouseMoved events with nonzero userData from its own pid, which would
/// otherwise take over every run. Keyboard and button events from these sources
/// still count as foreign.
public struct GuardConfig: Codable, Equatable, Sendable {
    public var ignore_pointer_sources: [String]
    public static let defaults = GuardConfig(ignore_pointer_sources: ["VoiceOver"])

    public init(ignore_pointer_sources: [String]) { self.ignore_pointer_sources = ignore_pointer_sources }

    public static func load(path: String) -> GuardConfig {
        guard let d = FileManager.default.contents(atPath: path),
              let c = try? JSONDecoder().decode(GuardConfig.self, from: d) else { return defaults }
        return c
    }

    /// True when an event of `kind` posted by process `name` is ignorable noise.
    public func ignores(kind: GuardEventKind, sourceName: String?) -> Bool {
        guard case .mouse = kind, let n = sourceName else { return false }
        return ignore_pointer_sources.contains(n)
    }
}
