@testable import CUAStreamCore
import XCTest

/// Regression (2026-12-18): while a run was live the guard classified a
/// foreign click, flipped to taken_over — and the human's click never reached the
/// page. SPEC §3.1: the tap passes every event through; only the doctor's own
/// self-test events are removed. The action is applied after the event returns.
final class TapDispositionTests: XCTestCase {
    let allKinds: [GuardEventKind] = [.keyDown(keycode: 0), .keyUp(keycode: 0), .flagsChanged, .mouse, .button, .scroll,
                                      .keyDown(keycode: KeyCodes.escKeycode), .keyUp(keycode: KeyCodes.escKeycode)]

    func testForeignTakeoverTriggerIsPassedThrough() {
        for kind in [GuardEventKind.mouse, .button, .scroll, .keyDown(keycode: 0), .keyUp(keycode: 0), .flagsChanged] {
            var c = GuardCore()
            let o = c.tap(ts: 1, kind: kind, verdict: .foreign("outside_intent_window"), selfTest: false)
            XCTAssertEqual(o.disposition, .pass, "\(kind): the human's takeover input must be delivered")
            guard case .takeover = o.action else { return XCTFail("\(kind) must fire TAKEOVER, got \(String(describing: o.action))") }
        }
    }

    func testEventsAfterTakeoverStillPass() {
        var c = GuardCore()
        _ = c.tap(ts: 1, kind: .mouse, verdict: .foreign("outside_intent_window"), selfTest: false)
        for (i, kind) in allKinds.enumerated() {
            let o = c.tap(ts: 1.01 + Double(i) * 0.01, kind: kind, verdict: .foreign("outside_intent_window"), selfTest: false)
            XCTAssertEqual(o, TapOutcome(disposition: .pass, action: nil), "\(kind) after takeover")
        }
    }

    func testAdapterEventsPassWithNoStateChange() {
        var c = GuardCore()
        for kind in allKinds {
            for v in [Verdict.adapter("marker"), .adapter("intent_window")] {
                XCTAssertEqual(c.tap(ts: 1, kind: kind, verdict: v, selfTest: false), TapOutcome(disposition: .pass, action: nil))
            }
        }
        XCTAssertNil(c.fired)
        XCTAssertNil(c.lastForeignEsc)
    }

    func testEscPairStopsAndBothEscPass() {
        var c = GuardCore()
        let esc = GuardEventKind.keyDown(keycode: KeyCodes.escKeycode)
        XCTAssertEqual(c.tap(ts: 1.0, kind: esc, verdict: .foreign("outside_intent_window"), selfTest: false),
                       TapOutcome(disposition: .pass, action: nil))
        XCTAssertEqual(c.tap(ts: 1.3, kind: esc, verdict: .foreign("outside_intent_window"), selfTest: false),
                       TapOutcome(disposition: .pass, action: .stop("esc_x2")))
    }

    func testOnlySelfTestEventsAreSwallowed() {
        var c = GuardCore()
        let esc = GuardEventKind.keyDown(keycode: KeyCodes.escKeycode)
        XCTAssertEqual(c.tap(ts: 1.0, kind: esc, verdict: .foreign("selftest"), selfTest: true).disposition, .swallow)
        XCTAssertEqual(c.tap(ts: 1.2, kind: esc, verdict: .foreign("selftest"), selfTest: true),
                       TapOutcome(disposition: .swallow, action: .stop("esc_x2")))
    }

    func testPassProbeIsForeignNotSelfTest() {
        // The doctor's pass-through probe must take the ordinary foreign path.
        XCTAssertEqual(classifyEvent(ts: 1, now: 1, userData: Attribution.passProbeMarker, sourcePid: 1, chain: nil, windows: []),
                       .foreign("outside_intent_window"))
        XCTAssertNotEqual(Attribution.passProbeMarker, Attribution.marker)
        XCTAssertNotEqual(Attribution.passProbeMarker, Attribution.selfTestMarker)
    }
}
