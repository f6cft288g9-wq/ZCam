import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Real-time hardware HEVC encoder producing length-prefixed access units.
///
/// Threading rules (important, prevents deadlocks with VideoToolbox):
/// - `encode` and `invalidate` must always be called from the same serial queue (the "encode queue").
/// - `configure`, `requestKeyframe`, `reset`, `takeStats` are thread-safe; they only set flags.
/// - The internal lock is never held while calling into VideoToolbox.
final class HEVCEncoder {
    struct EncodedFrame {
        let ptsNanos: Int64
        let index: UInt64
        let isKey: Bool
        let data: Data
        let format: VideoFormatPayload?   // present on keyframes
    }

    var onFrame: ((EncodedFrame) -> Void)?
    var onError: ((String) -> Void)?

    // Encode-queue confined
    private var session: VTCompressionSession?
    private var width = 0
    private var height = 0

    // Shared state (lock protected, tiny critical sections only)
    private let lock = NSLock()
    private var fps = 30
    private var bitrate = 50_000_000
    private var rateDirty = false
    private var forceKeyframe = true
    private var needsReset = false
    private var frameIndex: UInt64 = 0
    private var bytesSinceStats = 0
    private var framesSinceStats = 0

    deinit {
        invalidate()
    }

    func configure(bitrateMbps: Double, fps: Int) {
        lock.lock()
        bitrate = Int(bitrateMbps * 1_000_000)
        self.fps = max(1, fps)
        rateDirty = true
        lock.unlock()
    }

    func requestKeyframe() {
        lock.lock()
        forceKeyframe = true
        lock.unlock()
    }

    /// Rebuild the session before the next frame.
    func reset() {
        lock.lock()
        needsReset = true
        forceKeyframe = true
        lock.unlock()
    }

    /// Returns (bytes, frames) encoded since the previous call.
    func takeStats() -> (bytes: Int, frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        let s = (bytesSinceStats, framesSinceStats)
        bytesSinceStats = 0
        framesSinceStats = 0
        return s
    }

    /// Call on the encode queue.
    func invalidate() {
        guard let s = session else { return }
        session = nil
        width = 0
        height = 0
        VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(s)
    }

    /// Call on the encode queue.
    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        lock.lock()
        let wantReset = needsReset
        needsReset = false
        var force = forceKeyframe
        forceKeyframe = false
        let dirty = rateDirty
        rateDirty = false
        let currentBitrate = bitrate
        let currentFps = fps
        lock.unlock()

        if wantReset { invalidate() }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        if session == nil || w != width || h != height {
            invalidate()
            guard createSession(width: w, height: h, bitrate: currentBitrate, fps: currentFps) else { return }
            force = true
        } else if dirty, let session {
            Self.applyRate(session, bitrate: currentBitrate, fps: currentFps)
        }
        guard let session else { return }

        let properties: CFDictionary? = force ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary) : nil
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: CMTimeScale(currentFps)),
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            self?.handleOutput(status: status, sampleBuffer: sampleBuffer)
        }

        if status != noErr {
            // Session can become invalid after the app was backgrounded; rebuild on the next frame.
            invalidate()
            requestKeyframe()
            if status != kVTInvalidSessionErr {
                onError?("视频编码失败（\(status)），已自动重建编码器")
            }
        }
    }

    // MARK: Private

    private func createSession(width: Int, height: Int, bitrate: Int, fps: Int) -> Bool {
        var spec: CFDictionary?
        #if os(macOS)
        spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue] as CFDictionary
        #endif
        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &newSession
        )
        guard status == noErr, let newSession else {
            onError?("无法创建 HEVC 编码器（\(status)）")
            return false
        }
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1.0))
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(newSession, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        Self.applyRate(newSession, bitrate: bitrate, fps: fps)
        VTCompressionSessionPrepareToEncodeFrames(newSession)

        session = newSession
        self.width = width
        self.height = height
        return true
    }

    private static func applyRate(_ session: VTCompressionSession, bitrate: Int, fps: Int) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        // Allow short peaks up to 1.5x per second so detailed scenes keep quality.
        let bytesPerSecond = Double(bitrate) * 1.5 / 8.0
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [NSNumber(value: bytesPerSecond), NSNumber(value: 1.0)] as CFArray)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps))
    }

    /// Runs on a VideoToolbox callback thread.
    private func handleOutput(status: OSStatus, sampleBuffer: CMSampleBuffer?) {
        guard status == noErr, let sampleBuffer, CMSampleBufferDataIsReady(sampleBuffer),
              let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var isKey = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }

        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let copyStatus = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copyStatus == noErr else { return }

        lock.lock()
        let currentFps = fps
        bytesSinceStats += length
        framesSinceStats += 1
        frameIndex += 1
        let index = frameIndex
        lock.unlock()

        var format: VideoFormatPayload?
        if isKey, let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            format = VideoFormatPayload(width: Int(dims.width), height: Int(dims.height), fps: currentFps, parameterSets: Self.parameterSets(from: desc))
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let nanos = CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .roundHalfAwayFromZero).value
        onFrame?(EncodedFrame(ptsNanos: nanos, index: index, isKey: isKey, data: data, format: format))
    }

    static func parameterSets(from desc: CMFormatDescription) -> [Data] {
        var count = 0
        var nalHeaderLength: Int32 = 0
        let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            desc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeaderLength
        )
        guard status == noErr, count > 0 else { return [] }
        var sets: [Data] = []
        for i in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                desc, parameterSetIndex: i, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ) == noErr, let pointer {
                sets.append(Data(bytes: pointer, count: size))
            }
        }
        return sets
    }
}
