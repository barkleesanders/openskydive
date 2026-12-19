@testable import CUAStreamCore
import XCTest

final class SettledDetectorTests: XCTestCase {
    /// Feed a synthetic diff sequence at `fps`, starting at t0. Returns last ts.
    @discardableResult
    func feed(_ d: inout SettledDetector, _ diffs: [Double?], t0: Double, fps: Double = 12) -> Double {
        var t = t0
        for (i, x) in diffs.enumerated() {
            t = t0 + Double(i) / fps
            d.observe(ts: t, diff: x)
        }
        return t
    }

    func testNoFramesIsNotSettled() {
        let d = SettledDetector()
        XCTAssertFalse(d.isSettled(now: 100))
    }

    func testFirstFrameCountsAsActivity() {
        var d = SettledDetector()
        d.observe(ts: 10, diff: nil)
        XCTAssertFalse(d.isSettled(now: 10.2))
        XCTAssertTrue(d.isSettled(now: 10.4))
    }

    func testAnimationIsNotSettled() {
        // 1 s animation at 12 fps: every frame changes well above threshold.
        var d = SettledDetector(threshold: 0.002, quietMs: 400)
        var t = 0.0
        for i in 0..<12 {
            t = Double(i) / 12
            d.observe(ts: t, diff: 0.03)
            XCTAssertFalse(d.isSettled(now: t), "frame \(i) of the animation read as settled")
        }
    }

    func testQuietSettlesWithinWindow() {
        var d = SettledDetector(threshold: 0.002, quietMs: 400)
        let animEnd = feed(&d, Array(repeating: 0.02, count: 12), t0: 0)
        // Then quiet frames (below threshold) for 1 s.
        var settledAt: Double?
        for i in 1...12 {
            let t = animEnd + Double(i) / 12
            d.observe(ts: t, diff: 0.0005)
            if settledAt == nil, d.isSettled(now: t) { settledAt = t }
        }
        XCTAssertNotNil(settledAt)
        let lag = settledAt! - animEnd
        XCTAssertGreaterThanOrEqual(lag, 0.4 - 1e-9)
        XCTAssertLessThanOrEqual(lag, 0.4 + 1.0 / 12 + 1e-9, "settled later than quiet window + one frame (T0 asks ≤800 ms)")
    }

    func testStaticScreenWithNoFramesSettlesByTime() {
        // SCStream delivers nothing on a static screen: settledness is time-based.
        var d = SettledDetector(threshold: 0.002, quietMs: 400)
        d.observe(ts: 0, diff: nil)
        d.observe(ts: 0.1, diff: 0.05)
        XCTAssertFalse(d.isSettled(now: 0.3))
        XCTAssertTrue(d.isSettled(now: 0.55))
    }

    func testBlipResetsQuietWindow() {
        var d = SettledDetector(threshold: 0.002, quietMs: 400)
        feed(&d, [nil, 0, 0, 0, 0, 0, 0], t0: 0)        // settled by ~0.42
        XCTAssertTrue(d.isSettled(now: 0.6))
        d.observe(ts: 0.6, diff: 0.01)                   // a transient (cursor blink, toast)
        XCTAssertFalse(d.isSettled(now: 0.7))
        XCTAssertTrue(d.isSettled(now: 1.0))
    }

    func testThresholdBoundary() {
        var d = SettledDetector(threshold: 0.002, quietMs: 400)
        d.observe(ts: 0, diff: nil)
        d.observe(ts: 1, diff: 0.002)                   // == threshold counts as activity
        XCTAssertFalse(d.isSettled(now: 1.2))
        d.observe(ts: 1.5, diff: 0.0019999)             // just below: quiet
        XCTAssertTrue(d.isSettled(now: 1.45 + 0.4))
    }

    func testSinceAnchorForWaitSettled() {
        var d = SettledDetector(threshold: 0.002, quietMs: 400)
        d.observe(ts: 0, diff: nil)
        XCTAssertTrue(d.isSettled(now: 5))
        // An action issued at t=5: must wait the quiet window from 5 before trusting "settled".
        XCTAssertFalse(d.isSettled(now: 5.2, since: 5))
        XCTAssertTrue(d.isSettled(now: 5.41, since: 5))
        XCTAssertTrue(SettledDetector.settled(lastActivity: 0, now: 5.41, since: 5, quietMs: 400))
        XCTAssertFalse(SettledDetector.settled(lastActivity: nil, now: 5.41, since: 5, quietMs: 400))
    }

    func testLumaDiffOnSyntheticBuffers() {
        let w = 128, h = 72, bpr = w * 4
        var black = [UInt8](repeating: 0, count: bpr * h)
        for i in stride(from: 3, to: black.count, by: 4) { black[i] = 255 }
        var white = [UInt8](repeating: 255, count: bpr * h)
        var half = black
        for y in 0..<h { for x in 0..<(w / 2) { let o = y * bpr + x * 4; half[o] = 255; half[o + 1] = 255; half[o + 2] = 255 } }
        let gb = black.withUnsafeBytes { LumaDiff.downscaleBGRA($0.baseAddress!, width: w, height: h, bytesPerRow: bpr, sampleStride: 1) }
        let gw = white.withUnsafeMutableBytes { LumaDiff.downscaleBGRA($0.baseAddress!, width: w, height: h, bytesPerRow: bpr, sampleStride: 1) }
        let gh = half.withUnsafeBytes { LumaDiff.downscaleBGRA($0.baseAddress!, width: w, height: h, bytesPerRow: bpr, sampleStride: 1) }
        XCTAssertEqual(gb.count, 64 * 36)
        XCTAssertEqual(LumaDiff.meanAbsDiff(gb, gb), 0, accuracy: 1e-9)
        XCTAssertEqual(LumaDiff.meanAbsDiff(gb, gw), 1, accuracy: 1e-3)
        XCTAssertEqual(LumaDiff.meanAbsDiff(gb, gh), 0.5, accuracy: 1e-3)
        XCTAssertEqual(LumaDiff.stats(gb).variance, 0, accuracy: 1e-9)
        XCTAssertGreaterThan(LumaDiff.stats(gh).variance, 0.2)
        XCTAssertEqual(LumaDiff.meanAbsDiff([0, 1], [0]), 1.0)
    }
}

final class HeldStateTests: XCTestCase {
    func testHoldReleaseBookkeeping() {
        var h = HeldState()
        XCTAssertTrue(h.isEmpty)
        XCTAssertTrue(h.hold("shift"))
        XCTAssertFalse(h.hold("shift"), "double hold must not double-post")
        XCTAssertTrue(h.hold("cmd"))
        XCTAssertTrue(h.hold("mouse_left"))
        XCTAssertEqual(h.keys, ["shift", "cmd"])
        XCTAssertEqual(h.buttons, ["mouse_left"])
        XCTAssertTrue(h.release("shift"))
        XCTAssertFalse(h.release("shift"))
        XCTAssertFalse(h.release("alt"))
        XCTAssertEqual(h.keys, ["cmd"])
    }

    func testReleaseAllOrderAndClears() {
        var h = HeldState()
        for n in ["shift", "alt", "a", "mouse_left", "mouse_right"] { h.hold(n) }
        let order = h.releaseAll()
        XCTAssertEqual(order, ["mouse_right", "mouse_left", "a", "alt", "shift"])
        XCTAssertTrue(h.isEmpty)
        XCTAssertEqual(h.releaseAll(), [])
    }

    func testModifierFlags() {
        var h = HeldState()
        XCTAssertEqual(h.modifierFlags, 0)
        h.hold("shift"); h.hold("cmd"); h.hold("a")
        XCTAssertEqual(h.modifierFlags, 0x0002_0000 | 0x0010_0000)
        h.release("shift")
        XCTAssertEqual(h.modifierFlags, 0x0010_0000)
    }

    func testPersistenceRoundTrip() throws {
        var h = HeldState()
        h.hold("shift"); h.hold("mouse_left")
        let d = try JSONEncoder().encode(h)
        let back = try JSONDecoder().decode(HeldState.self, from: d)
        XCTAssertEqual(back, h)
        XCTAssertEqual(back.all, ["mouse_left", "shift"])
    }
}
