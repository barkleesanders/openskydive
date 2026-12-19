import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// Optional `--record FILE`: the capture's sample buffers → VTCompressionSession
/// (H.264, realtime) → AVAssetWriter MP4 in passthrough. The Skydive-faithful
/// encode path, kept only as the run's own evidence.
final class Recorder {
    let url: URL
    let width: Int
    let height: Int
    let fps: Int
    private let q = DispatchQueue(label: "cuastream.recorder")
    private var session: VTCompressionSession?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var started = false
    private(set) var encoded = 0
    private(set) var failed: String?

    init(url: URL, width: Int, height: Int, fps: Int) throws {
        self.url = url
        self.width = width
        self.height = height
        self.fps = fps
        try? FileManager.default.removeItem(at: url)
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                            imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard st == noErr, let s else {
            throw NSError(domain: "cuastream.recorder", code: Int(st), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed \(st)"])
        }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
    }

    func append(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard let s = session, failed == nil else { return }
        VTCompressionSessionEncodeFrame(s, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sb in
            guard let self else { return }
            guard status == noErr, let sb else {
                self.q.async { self.failed = "encode status \(status)" }
                return
            }
            self.q.async { self.write(sb) }
        }
    }

    private func write(_ sb: CMSampleBuffer) {
        if writer == nil {
            do {
                let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
                let i = AVAssetWriterInput(mediaType: .video, outputSettings: nil,
                                           sourceFormatHint: CMSampleBufferGetFormatDescription(sb))
                i.expectsMediaDataInRealTime = true
                guard w.canAdd(i) else { failed = "writer cannot add input"; return }
                w.add(i)
                guard w.startWriting() else { failed = "startWriting: \(w.error?.localizedDescription ?? "?")"; return }
                writer = w
                input = i
            } catch {
                failed = "AVAssetWriter: \(error.localizedDescription)"
                return
            }
        }
        guard let w = writer, let i = input else { return }
        if !started {
            w.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sb))
            started = true
        }
        if i.isReadyForMoreMediaData {
            if i.append(sb) { encoded += 1 }
        }
    }

    /// Flush the encoder and finalize the MP4. Blocks up to `timeout` seconds.
    func finish(timeout: Double = 5) -> [String: Any] {
        if let s = session {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
            session = nil
        }
        let done = DispatchSemaphore(value: 0)
        q.async {
            guard let w = self.writer, let i = self.input else { done.signal(); return }
            i.markAsFinished()
            w.finishWriting { done.signal() }
        }
        let timedOut = done.wait(timeout: .now() + timeout) == .timedOut
        var out: [String: Any] = ["path": url.path, "encoded_frames": encoded]
        if let f = failed { out["error"] = f }
        if timedOut { out["error"] = "finishWriting timed out" }
        if let e = writer?.error { out["writer_error"] = e.localizedDescription }
        return out
    }
}
