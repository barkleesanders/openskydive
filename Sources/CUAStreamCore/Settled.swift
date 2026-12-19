import Foundation

/// Settled detector (SPEC §3.1): settled = per-frame diff below `threshold`
/// continuously for `quietMs`. Time-based, not frame-count-based, because
/// ScreenCaptureKit stops delivering complete frames when nothing changes —
/// a static screen produces *no* frames, which must still read as settled.
public struct SettledDetector: Equatable, Sendable {
    public var threshold: Double
    public var quietMs: Double
    /// Wall time (s) of the most recent frame whose diff was >= threshold
    /// (the first frame counts as activity: nothing to compare it to).
    public private(set) var lastActivity: Double?
    public private(set) var lastFrame: Double?
    public private(set) var frames: Int = 0

    public init(threshold: Double = 0.002, quietMs: Double = 400) {
        self.threshold = threshold
        self.quietMs = quietMs
    }

    /// Feed one complete frame. `diff == nil` means "no previous frame".
    public mutating func observe(ts: Double, diff: Double?) {
        frames += 1
        lastFrame = ts
        if diff == nil || diff! >= threshold { lastActivity = ts }
    }

    /// Settled at time `now`. If `since` is given, the quiet window must also
    /// have elapsed since `since` (used by wait-settled so an action issued at
    /// `since` gets a chance to start animating before we call it settled).
    public func isSettled(now: Double, since: Double? = nil) -> Bool {
        guard frames > 0, let act = lastActivity else { return false }
        let anchor = max(act, since ?? -Double.infinity)
        return (now - anchor) * 1000.0 >= quietMs
    }

    /// Pure helper for status consumers that only have the persisted fields.
    public static func settled(lastActivity: Double?, now: Double, since: Double?, quietMs: Double) -> Bool {
        guard let act = lastActivity else { return false }
        return (now - max(act, since ?? -Double.infinity)) * 1000.0 >= quietMs
    }
}

/// Luma downscale + diff (SPEC §3.1: mean absolute luma difference on 64×36).
public enum LumaDiff {
    public static let gridW = 64
    public static let gridH = 36

    /// Box-average luma of a BGRA8 buffer into a 64×36 grid, values in 0...1.
    /// `sampleStride` skips pixels inside each cell for speed (1 = exact average).
    public static func downscaleBGRA(_ base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int,
                                     sampleStride: Int = 4) -> [Float] {
        var out = [Float](repeating: 0, count: gridW * gridH)
        guard width > 0, height > 0 else { return out }
        let st = max(1, sampleStride)
        let px = base.assumingMemoryBound(to: UInt8.self)
        for gy in 0..<gridH {
            let y0 = gy * height / gridH, y1 = max(y0 + 1, (gy + 1) * height / gridH)
            for gx in 0..<gridW {
                let x0 = gx * width / gridW, x1 = max(x0 + 1, (gx + 1) * width / gridW)
                var sum: Float = 0
                var n: Float = 0
                var y = y0
                while y < y1 {
                    let row = px + y * bytesPerRow
                    var x = x0
                    while x < x1 {
                        let p = row + x * 4
                        // BGRA → Rec.601 luma
                        sum += 0.114 * Float(p[0]) + 0.587 * Float(p[1]) + 0.299 * Float(p[2])
                        n += 1
                        x += st
                    }
                    y += st
                }
                out[gy * gridW + gx] = n > 0 ? sum / n / 255.0 : 0
            }
        }
        return out
    }

    /// Mean absolute difference of two equal-size grids, 0...1.
    public static func meanAbsDiff(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1.0 }
        var s: Double = 0
        for i in 0..<a.count { s += Double(abs(a[i] - b[i])) }
        return s / Double(a.count)
    }

    /// Mean and variance of a grid (used by doctor's "non-blank" positive control).
    public static func stats(_ a: [Float]) -> (mean: Double, variance: Double) {
        guard !a.isEmpty else { return (0, 0) }
        let m = a.reduce(0.0) { $0 + Double($1) } / Double(a.count)
        let v = a.reduce(0.0) { $0 + (Double($1) - m) * (Double($1) - m) } / Double(a.count)
        return (m, v)
    }
}
