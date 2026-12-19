import CoreImage
import CoreMedia
import CUAStreamCore
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// SCStream → JPEG frame ring + frames.jsonl + settled detector (SPEC §3.1).
/// Diff/settled run for every complete frame on the capture queue (cheap:
/// a strided 64×36 luma grid). JPEG encode runs on its own queue and drops
/// frames when it falls behind, so temporal density of *settledness* never
/// depends on encode speed.
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Config {
        var fps: Int = 12
        var threshold: Double = 0.002
        var quietMs: Double = 400
        var ring: Int = 300
        var jpegQuality: Double = 0.7
    }

    let paths: RunPaths
    let cfg: Config
    let captureQueue = DispatchQueue(label: "cuastream.capture")
    let encodeQueue = DispatchQueue(label: "cuastream.encode")
    let ciContext = CIContext(options: [.cacheIntermediates: false])
    let lock = NSLock()

    private var stream: SCStream?
    private var prevGrid: [Float]?
    private(set) var detector: SettledDetector
    private(set) var seq = 0
    private(set) var written = 0
    private(set) var dropped = 0
    private(set) var lastDiff: Double?
    private(set) var width = 0
    private(set) var height = 0
    private var encoding = false
    private var ringSeqs: [Int] = []
    var recorder: Recorder?
    var onFirstFrame: (() -> Void)?
    var onStreamError: ((Error) -> Void)?

    init(paths: RunPaths, cfg: Config) {
        self.paths = paths
        self.cfg = cfg
        self.detector = SettledDetector(threshold: cfg.threshold, quietMs: cfg.quietMs)
    }

    /// Snapshot of detector state for status.json.
    func snapshot() -> (seq: Int, written: Int, dropped: Int, diff: Double?, lastFrame: Double?, lastActivity: Double?, settled: Bool, w: Int, h: Int) {
        lock.lock(); defer { lock.unlock() }
        return (seq, written, dropped, lastDiff, detector.lastFrame, detector.lastActivity,
                detector.isSettled(now: now()), width, height)
    }

    /// Build the content filter: a display (by CGDirectDisplayID, default main)
    /// or a single window (by CGWindowID).
    static func filter(display: UInt32?, window: UInt32?) async throws -> (SCContentFilter, Int, Int, String, CGRect) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        if let wid = window {
            guard let w = content.windows.first(where: { $0.windowID == wid }) else {
                throw NSError(domain: "cuastream", code: 4, userInfo: [NSLocalizedDescriptionKey: "window \(wid) not found among on-screen windows"])
            }
            let f = SCContentFilter(desktopIndependentWindow: w)
            let scale = Double(f.pointPixelScale)
            let r = f.contentRect
            return (f, Int(r.width * scale), Int(r.height * scale), "window:\(wid)", w.frame)
        }
        let did = display ?? CGMainDisplayID()
        guard let d = content.displays.first(where: { $0.displayID == did }) else {
            throw NSError(domain: "cuastream", code: 4, userInfo: [NSLocalizedDescriptionKey: "display \(did) not found (cua displays lists ids)"])
        }
        let f = SCContentFilter(display: d, excludingWindows: [])
        var pw = d.width, ph = d.height
        if let mode = CGDisplayCopyDisplayMode(did) { pw = mode.pixelWidth; ph = mode.pixelHeight }
        return (f, pw, ph, "display:\(did)", d.frame)
    }

    func start(filter: SCContentFilter, width: Int, height: Int) async throws {
        try FileManager.default.createDirectory(at: paths.frames, withIntermediateDirectories: true)
        let c = SCStreamConfiguration()
        c.width = width
        c.height = height
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, min(30, cfg.fps))))
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.showsCursor = true
        c.queueDepth = 6
        let s = SCStream(filter: filter, configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await s.startCapture()
        stream = s
    }

    func stop() async {
        if let s = stream { try? await s.stopCapture() }
        stream = nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError?(error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid else { return }
        guard let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = atts.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        guard status == .complete, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let ts = now()

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var grid: [Float] = []
        if let base = CVPixelBufferGetBaseAddress(pb) {
            grid = LumaDiff.downscaleBGRA(base, width: w, height: h, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                          sampleStride: max(1, min(w / LumaDiff.gridW, h / LumaDiff.gridH) / 4))
        }
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)

        let diff: Double? = prevGrid.map { LumaDiff.meanAbsDiff($0, grid) }
        prevGrid = grid

        lock.lock()
        seq += 1
        let mySeq = seq
        detector.observe(ts: ts, diff: diff)
        let settled = detector.isSettled(now: ts)
        lastDiff = diff
        width = w; height = h
        let busy = encoding
        if !busy { encoding = true } else { dropped += 1 }
        lock.unlock()

        recorder?.append(pixelBuffer: pb, pts: CMSampleBufferGetPresentationTimeStamp(sb))

        if mySeq == 1 { onFirstFrame?() }

        if busy {
            RunStore.appendLine(FrameLine(seq: mySeq, ts: ts, diff: diff, settled: settled, jpeg: false), to: paths.framesLog)
            return
        }
        let image = CIImage(cvPixelBuffer: pb)
        encodeQueue.async { [weak self] in
            guard let self else { return }
            let ok = self.writeJPEG(image, seq: mySeq, ts: ts, diff: diff)
            RunStore.appendLine(FrameLine(seq: mySeq, ts: ts, diff: diff, settled: settled, jpeg: ok), to: self.paths.framesLog)
            self.lock.lock()
            self.encoding = false
            if ok { self.written += 1 }
            self.lock.unlock()
        }
    }

    private func writeJPEG(_ image: CIImage, seq: Int, ts: Double, diff: Double?) -> Bool {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let data = ciContext.jpegRepresentation(of: image, colorSpace: cs,
                                                      options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): cfg.jpegQuality])
        else { return false }
        let url = paths.frame(seq)
        do { try data.write(to: url) } catch { return false }
        // latest.jpg: hard-link the new frame to a temp name, rename over latest (atomic).
        let tmp = paths.dir.appendingPathComponent(".latest.\(seq).jpg")
        try? FileManager.default.removeItem(at: tmp)
        if link(url.path, tmp.path) != 0 { try? data.write(to: tmp) }
        rename(tmp.path, paths.latestJPEG.path)
        try? RunStore.write(LatestFrame(seq: seq, ts: ts, diff: diff, file: url.lastPathComponent), to: paths.latestJSON)
        // Ring: keep the newest `ring` JPEGs on disk (encode queue owns this list).
        ringSeqs.append(seq)
        while ringSeqs.count > cfg.ring { unlink(paths.frame(ringSeqs.removeFirst()).path) }
        return true
    }
}

/// One-shot capture probe for `doctor`: run a 1 s stream on the main display,
/// count complete frames, and measure luma variance of the last one.
final class CaptureProbe: NSObject, SCStreamOutput {
    private let q = DispatchQueue(label: "cuastream.probe")
    private(set) var frames = 0
    private(set) var lastStats: (mean: Double, variance: Double)?
    private(set) var dims: (Int, Int) = (0, 0)

    func run(seconds: Double) async -> [String: Any] {
        do {
            let (f, w, h, target, _) = try await CaptureEngine.filter(display: nil, window: nil)
            let c = SCStreamConfiguration()
            c.width = max(64, w / 4); c.height = max(36, h / 4)
            c.minimumFrameInterval = CMTime(value: 1, timescale: 12)
            c.pixelFormat = kCVPixelFormatType_32BGRA
            let s = SCStream(filter: f, configuration: c, delegate: nil)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
            try await s.startCapture()
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            try? await s.stopCapture()
            let st = q.sync { lastStats }
            let n = q.sync { frames }
            let nonBlank = (st?.variance ?? 0) > 1e-5
            return ["ran": true, "target": target, "frames": n, "width": dims.0, "height": dims.1,
                    "luma_mean": st?.mean ?? 0, "luma_variance": st?.variance ?? 0,
                    "ok": n > 0 && nonBlank, "non_blank": nonBlank]
        } catch {
            return ["ran": true, "ok": false, "error": "\(error.localizedDescription)"]
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = atts.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let g = LumaDiff.downscaleBGRA(base, width: w, height: h, bytesPerRow: CVPixelBufferGetBytesPerRow(pb), sampleStride: 2)
            lastStats = LumaDiff.stats(g)
        }
        dims = (w, h)
        frames += 1
    }
}
