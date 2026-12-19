@testable import CUAStreamCore
import XCTest

final class AttributionTests: XCTestCase {
    let doPid: Int32 = 4242

    func win(_ s: Double, _ e: Double?) -> IntentWindow { IntentWindow(id: "i", kind: "click", pid: doPid, start: s, end: e) }

    func testMarkerAlwaysAdapter() {
        XCTAssertEqual(classifyEvent(ts: 99, now: 99, userData: Attribution.marker, sourcePid: 1, chain: nil, windows: []), .adapter("marker"))
    }

    func testOutsideWindowIsForeign() {
        let w = [win(10, 10.2)]
        XCTAssertEqual(classifyEvent(ts: 11, now: 11, userData: 0, sourcePid: 0, chain: nil, windows: w), .foreign("outside_intent_window"))
        XCTAssertEqual(classifyEvent(ts: 9.9, now: 11, userData: 0, sourcePid: 0, chain: nil, windows: w), .foreign("outside_intent_window"))
    }

    func testSlackIs75ms() {
        let w = [win(10, 10.2)]
        XCTAssertTrue(classifyEvent(ts: 9.93, now: 11, userData: 0, sourcePid: 0, chain: nil, windows: w).isAdapter)
        XCTAssertTrue(classifyEvent(ts: 10.27, now: 11, userData: 0, sourcePid: 0, chain: nil, windows: w).isAdapter)
        XCTAssertFalse(classifyEvent(ts: 9.92, now: 11, userData: 0, sourcePid: 0, chain: nil, windows: w).isAdapter)
        XCTAssertFalse(classifyEvent(ts: 10.28, now: 11, userData: 0, sourcePid: 0, chain: nil, windows: w).isAdapter)
    }

    func testOpenWindowExtendsToNowButCaps() {
        let w = [win(10, nil)]
        XCTAssertTrue(classifyEvent(ts: 12, now: 12, userData: 0, sourcePid: 0, chain: nil, windows: w).isAdapter)
        XCTAssertFalse(classifyEvent(ts: 45, now: 45, userData: 0, sourcePid: 0, chain: nil, windows: w).isAdapter, "crashed do must not open a 30 s+ blind spot")
    }

    func testLineageVetoInsideWindow() {
        let w = [win(10, 10.5)]
        // Poster resolved to a chain that does NOT include the do process → foreign even inside the window.
        XCTAssertEqual(classifyEvent(ts: 10.1, now: 10.1, userData: 0, sourcePid: 900, chain: [900, 800, 1], windows: w), .foreign("lineage_veto"))
        // Chain includes the do process (cliclick ← cua ← do) → adapter.
        XCTAssertEqual(classifyEvent(ts: 10.1, now: 10.1, userData: 0, sourcePid: 900, chain: [900, 850, doPid, 700], windows: w), .adapter("intent_window"))
        // Unresolved chain (poster already exited) → window decides.
        XCTAssertEqual(classifyEvent(ts: 10.1, now: 10.1, userData: 0, sourcePid: 900, chain: [900], windows: w), .adapter("intent_window"))
        // Hardware event (pid 0) → no veto possible.
        XCTAssertEqual(classifyEvent(ts: 10.1, now: 10.1, userData: 0, sourcePid: 0, chain: nil, windows: w), .adapter("intent_window"))
    }

    func testSelfTestMarkerIsForeign() {
        XCTAssertEqual(classifyEvent(ts: 10.1, now: 10.1, userData: Attribution.selfTestMarker, sourcePid: 1, chain: nil, windows: [win(10, 11)]), .foreign("selftest"))
    }

    func testFoldIntents() {
        let recs = [IntentRecord(id: "a", phase: "open", kind: "click", pid: 1, ts: 1),
                    IntentRecord(id: "b", phase: "open", kind: "text", pid: 2, ts: 2),
                    IntentRecord(id: "a", phase: "close", kind: "click", pid: 1, ts: 1.3)]
        let w = foldIntents(recs)
        XCTAssertEqual(w["a"], IntentWindow(id: "a", kind: "click", pid: 1, start: 1, end: 1.3))
        XCTAssertEqual(w["b"]?.end, nil)
        // close-before-open (out-of-order read) still yields a window.
        let w2 = foldIntents([IntentRecord(id: "c", phase: "close", kind: "k", pid: 3, ts: 5), IntentRecord(id: "c", phase: "open", kind: "k", pid: 3, ts: 4.8)])
        XCTAssertEqual(w2["c"], IntentWindow(id: "c", kind: "k", pid: 3, start: 4.8, end: 5))
    }
}

final class GuardCoreTests: XCTestCase {
    let foreign = Verdict.foreign("outside_intent_window")
    let adapter = Verdict.adapter("intent_window")

    func testEscTwiceWithin700msStops() {
        var g = GuardCore()
        XCTAssertNil(g.handle(ts: 1.0, kind: .keyDown(keycode: 53), verdict: foreign))
        XCTAssertNil(g.handle(ts: 1.05, kind: .keyUp(keycode: 53), verdict: foreign))
        XCTAssertEqual(g.handle(ts: 1.6, kind: .keyDown(keycode: 53), verdict: foreign), .stop("esc_x2"))
        XCTAssertNil(g.handle(ts: 1.7, kind: .mouse, verdict: foreign), "fires once")
    }

    func testEscTooSlowDoesNotStop() {
        var g = GuardCore()
        XCTAssertNil(g.handle(ts: 1.0, kind: .keyDown(keycode: 53), verdict: foreign))
        XCTAssertNil(g.handle(ts: 1.75, kind: .keyDown(keycode: 53), verdict: foreign))
        XCTAssertEqual(g.handle(ts: 2.2, kind: .keyDown(keycode: 53), verdict: foreign), .stop("esc_x2"))
    }

    func testAdapterEscNeverStops() {
        var g = GuardCore()
        XCTAssertNil(g.handle(ts: 1.0, kind: .keyDown(keycode: 53), verdict: adapter))
        XCTAssertNil(g.handle(ts: 1.1, kind: .keyDown(keycode: 53), verdict: adapter))
        XCTAssertNil(g.fired)
    }

    func testForeignInputTakesOver() {
        var g = GuardCore()
        XCTAssertNil(g.handle(ts: 1, kind: .mouse, verdict: adapter))
        XCTAssertNil(g.handle(ts: 1, kind: .keyDown(keycode: 0), verdict: adapter))
        if case .takeover(let why)? = g.handle(ts: 2, kind: .keyDown(keycode: 0), verdict: foreign) {
            XCTAssertTrue(why.contains("keyDown kc=0"))
        } else { XCTFail("expected takeover") }
    }

    func testEachForeignKindTakesOver() {
        for k: GuardEventKind in [.mouse, .scroll, .flagsChanged, .keyUp(keycode: 1), .keyDown(keycode: 49)] {
            var g = GuardCore()
            guard case .takeover? = g.handle(ts: 1, kind: k, verdict: .foreign("lineage_veto")) else { return XCTFail("\(k)") }
        }
    }

    func testSingleForeignEscIsNotTakeover() {
        var g = GuardCore()
        XCTAssertNil(g.handle(ts: 1, kind: .keyDown(keycode: 53), verdict: foreign))
        XCTAssertNil(g.handle(ts: 1.02, kind: .keyUp(keycode: 53), verdict: foreign))
        XCTAssertNil(g.fired)
    }
}

final class RunStoreTests: XCTestCase {
    func testAtomicWriteReadAndLines() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rs-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = RunPaths(dir)
        try RunStore.write(ControlFile(run_id: "r1", state: .live, reason: "x", ts: 5), to: p.control)
        XCTAssertEqual(RunStore.read(ControlFile.self, from: p.control), ControlFile(run_id: "r1", state: .live, reason: "x", ts: 5))
        RunStore.appendLine(IntentRecord(id: "a", phase: "open", kind: "k", pid: 1, ts: 1), to: p.intents)
        RunStore.appendLine(IntentRecord(id: "a", phase: "close", kind: "k", pid: 1, ts: 2), to: p.intents)
        XCTAssertEqual(RunStore.readLines(IntentRecord.self, from: p.intents).count, 2)
        // Not live: control live but no status/daemon.
        XCTAssertFalse(RunStore.isLive(p).0)
        var s = StatusFile(run_id: "r1", state: .live, pid: getpid(), fps: 12, threshold: 0.002, quiet_ms: 400, target: "display:1")
        try RunStore.write(s, to: p.status)
        XCTAssertTrue(RunStore.isLive(p).0)
        s.pid = 999_999
        try RunStore.write(s, to: p.status)
        XCTAssertFalse(RunStore.isLive(p).0, "dead daemon pid → not live")
        try RunStore.write(ControlFile(run_id: "r1", state: .taken_over), to: p.control)
        s.pid = getpid()
        try RunStore.write(s, to: p.status)
        XCTAssertFalse(RunStore.isLive(p).0, "taken_over → not live")
        XCTAssertEqual(p.frame(7).lastPathComponent, "frame-00000007.jpg")
    }
}

final class GuardConfigTests: XCTestCase {
    func testVoiceOverPointerMotionIgnoredButNotKeysOrButtons() {
        let c = GuardConfig.defaults
        XCTAssertTrue(c.ignores(kind: .mouse, sourceName: "VoiceOver"))
        XCTAssertFalse(c.ignores(kind: .button, sourceName: "VoiceOver"))
        XCTAssertFalse(c.ignores(kind: .keyDown(keycode: 0), sourceName: "VoiceOver"))
        XCTAssertFalse(c.ignores(kind: .mouse, sourceName: "cliclick"))
        XCTAssertFalse(c.ignores(kind: .mouse, sourceName: nil))
    }

    func testConfigFileOverridesDefaults() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("guard-\(UUID()).json")
        try Data(#"{"ignore_pointer_sources": ["Jiggler"]}"#.utf8).write(to: f)
        let c = GuardConfig.load(path: f.path)
        XCTAssertTrue(c.ignores(kind: .mouse, sourceName: "Jiggler"))
        XCTAssertFalse(c.ignores(kind: .mouse, sourceName: "VoiceOver"))
        XCTAssertEqual(GuardConfig.load(path: "/nonexistent.json"), .defaults)
    }

    func testForeignButtonTakesOver() {
        var g = GuardCore()
        guard case .takeover(let why)? = g.handle(ts: 1, kind: .button, verdict: .foreign("outside_intent_window")) else { return XCTFail() }
        XCTAssertTrue(why.hasPrefix("button"))
    }
}
