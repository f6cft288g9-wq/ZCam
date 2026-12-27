import AudioToolbox
import CoreMedia
import Foundation

/// Builds CoreMedia objects from wire payloads.
enum MediaAssembler {

    static func makeVideoFormat(_ payload: VideoFormatPayload) -> CMVideoFormatDescription? {
        guard payload.codec == VideoFormatPayload.codecHEVC, !payload.parameterSets.isEmpty else { return nil }
        let sets = payload.parameterSets
        let pointers = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, set.count))
            set.copyBytes(to: p, count: set.count)
            return p
        }
        defer { pointers.forEach { $0.deallocate() } }
        let constPointers = pointers.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)

        var extensions: CFDictionary?
        if payload.colorTag == VideoFormatPayload.color709 {
            extensions = [
                kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
                kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
                kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
            ] as CFDictionary
        }

        var desc: CMVideoFormatDescription?
        let status = constPointers.withUnsafeBufferPointer { ptrs in
            sizes.withUnsafeBufferPointer { sz in
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: sets.count,
                    parameterSetPointers: ptrs.baseAddress!,
                    parameterSetSizes: sz.baseAddress!,
                    nalUnitHeaderLength: 4,
                    extensions: extensions,
                    formatDescriptionOut: &desc
                )
            }
        }
        return status == noErr ? desc : nil
    }

    static func makeBlockBuffer(_ data: Data) -> CMBlockBuffer? {
        var block: CMBlockBuffer?
        let length = data.count
        guard length > 0,
              CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
              ) == noErr,
              let block else { return nil }
        let status = data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        return status == noErr ? block : nil
    }

    static func time(fromNanos nanos: Int64) -> CMTime {
        CMTime(value: nanos, timescale: 1_000_000_000)
    }

    /// Creates a video sample buffer. `displayImmediately` is for the live preview only.
    static func makeVideoSample(block: CMBlockBuffer, format: CMVideoFormatDescription, ptsNanos: Int64, fps: Int,
                                isKey: Bool, displayImmediately: Bool) -> CMSampleBuffer? {
        let pts = time(fromNanos: ptsNanos)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(max(1, fps))),
            presentationTimeStamp: pts,
            decodeTimeStamp: pts
        )
        var size = CMBlockBufferGetDataLength(block)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
        ) == noErr, let sample else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            if !isKey {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DependsOnOthers).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            if displayImmediately {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }

    static func makeAudioFormat(sampleRate: UInt32, channels: UInt8) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels) * 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels) * 2,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
        var desc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc
        )
        return status == noErr ? desc : nil
    }

    static func makeAudioSample(_ payload: AudioFramePayload, format: CMAudioFormatDescription) -> CMSampleBuffer? {
        guard payload.frameCount > 0, let block = makeBlockBuffer(payload.pcm) else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(payload.sampleRate)),
            presentationTimeStamp: time(fromNanos: payload.ptsNanos),
            decodeTimeStamp: .invalid
        )
        var sampleSize = Int(payload.channels) * 2
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: CMItemCount(payload.frameCount), sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample
        )
        return status == noErr ? sample : nil
    }

    /// Peak level in dBFS of 16-bit PCM.
    static func peakDecibels(_ pcm: Data) -> Float {
        var peak: Int32 = 0
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for s in samples {
                let v = abs(Int32(Int16(littleEndian: s)))
                if v > peak { peak = v }
            }
        }
        guard peak > 0 else { return -90 }
        return 20 * log10(Float(peak) / 32768)
    }
}
