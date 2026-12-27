import AudioToolbox
import CoreMedia
import Foundation

/// Converts captured audio sample buffers into 16-bit interleaved PCM (mono or stereo).
enum AudioPCM {
    static func convert(_ sampleBuffer: CMSampleBuffer) -> AudioFramePayload? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { return nil }
        let asbd = asbdPointer.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }

        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return nil }
        let inChannels = Int(asbd.mChannelsPerFrame)
        guard inChannels > 0 else { return nil }
        let outChannels = min(inChannels, 2)
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let bits = Int(asbd.mBitsPerChannel)

        var sizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &sizeNeeded, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil
        )
        guard sizeNeeded > 0 else { return nil }
        let listMemory = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { listMemory.deallocate() }
        let listPointer = listMemory.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: listPointer, bufferListSize: sizeNeeded,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block
        )
        guard status == noErr else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(listPointer)

        var out = Data(count: frames * outChannels * 2)
        let ok = out.withUnsafeMutableBytes { raw -> Bool in
            let dst = raw.bindMemory(to: Int16.self)
            for ch in 0..<outChannels {
                // Locate the source for this channel.
                let bufferIndex = nonInterleaved ? ch : 0
                guard bufferIndex < buffers.count, let base = buffers[bufferIndex].mData else { return false }
                let stride = nonInterleaved ? 1 : inChannels
                let offset = nonInterleaved ? 0 : ch
                for i in 0..<frames {
                    let idx = i * stride + offset
                    let value: Int16
                    if isFloat && bits == 32 {
                        let f = base.assumingMemoryBound(to: Float32.self)[idx]
                        value = Int16(max(-1, min(1, f)) * 32767)
                    } else if !isFloat && bits == 16 {
                        value = base.assumingMemoryBound(to: Int16.self)[idx]
                    } else if !isFloat && bits == 32 {
                        value = Int16(truncatingIfNeeded: base.assumingMemoryBound(to: Int32.self)[idx] >> 16)
                    } else {
                        return false
                    }
                    dst[i * outChannels + ch] = value.littleEndian
                }
            }
            return true
        }
        guard ok else { return nil }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let nanos = CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .roundHalfAwayFromZero).value
        return AudioFramePayload(ptsNanos: nanos, sampleRate: UInt32(asbd.mSampleRate.rounded()), channels: UInt8(outChannels),
                                 frameCount: UInt32(frames), pcm: out)
    }
}
