import AVFoundation
import CoreMedia
import Foundation

/// Writes the incoming HEVC stream (passthrough, no re-encode) and PCM audio (to AAC) into a MOV file.
/// Uses movie fragments so the file stays playable even if the app is killed mid-recording.
/// Not thread-safe: use from a single serial queue.
final class Recorder {
    enum State: Equatable {
        case idle
        case waitingForKeyframe
        case recording
        case finishing
    }

    struct Stats {
        var fileURL: URL?
        var part = 1
        var duration: Double = 0
        var bytes: Int64 = 0
        var videoFrames = 0
        var audioSamples = 0
        var gaps = 0
    }

    enum Event {
        case started(URL)
        case finished(URL, Stats, error: String?)
    }

    var onEvent: ((Event) -> Void)?

    private(set) var state: State = .idle
    private(set) var stats = Stats()
    var isActive: Bool { state == .waitingForKeyframe || state == .recording }

    private let queue: DispatchQueue
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var videoFormat: CMFormatDescription?
    private var pendingURL: URL?
    private var includeAudio = true
    private var startPTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var frameDuration = CMTime(value: 1, timescale: 30)
    private var pendingVideo: [CMSampleBuffer] = []
    private var pendingAudio: [CMSampleBuffer] = []

    /// Latest known audio format from the stream (set by the session).
    var audioFormat: CMAudioFormatDescription?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    /// Arms the recorder; the file is created at the next keyframe.
    func begin(url: URL, part: Int, includeAudio: Bool, fps: Int) {
        guard state == .idle else { return }
        pendingURL = url
        self.includeAudio = includeAudio
        frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        stats = Stats(fileURL: url, part: part)
        state = .waitingForKeyframe
    }

    func appendVideo(_ sample: CMSampleBuffer, isKey: Bool) {
        switch state {
        case .waitingForKeyframe:
            guard isKey, let format = CMSampleBufferGetFormatDescription(sample) else { return }
            guard openWriter(format: format, firstPTS: CMSampleBufferGetPresentationTimeStamp(sample)) else { return }
            appendVideoNow(sample)
        case .recording:
            appendVideoNow(sample)
        case .idle, .finishing:
            return
        }
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard state == .recording, let audioInput else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard startPTS.isValid, CMTimeCompare(pts, startPTS) >= 0 else { return }
        if !pendingAudio.isEmpty || !audioInput.isReadyForMoreMediaData {
            pendingAudio.append(sample)
            if pendingAudio.count > 400 { pendingAudio.removeFirst(pendingAudio.count - 400) }
            drain()
            return
        }
        if audioInput.append(sample) {
            stats.audioSamples += CMSampleBufferGetNumSamples(sample)
            stats.bytes += Int64(CMSampleBufferGetTotalSampleSize(sample) / 8)   // rough AAC estimate
        } else {
            failIfWriterFailed()
        }
    }

    /// The stream's format changed while recording (should not happen during normal use).
    func formatMatches(_ format: CMFormatDescription) -> Bool {
        guard let videoFormat else { return true }
        return CMFormatDescriptionEqual(videoFormat, otherFormatDescription: format)
    }

    func finish(reason: String? = nil) {
        switch state {
        case .idle, .finishing:
            return
        case .waitingForKeyframe:
            // Nothing written yet.
            state = .idle
            if let url = pendingURL {
                onEvent?(.finished(url, stats, error: reason ?? "没有收到画面，未生成文件"))
            }
            reset()
            return
        case .recording:
            break
        }
        guard let writer else { state = .idle; return }
        state = .finishing
        drain()
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        if CMTimeCompare(lastVideoPTS, startPTS) > 0 {
            writer.endSession(atSourceTime: CMTimeAdd(lastVideoPTS, frameDuration))
        }
        let finalStats = stats
        writer.finishWriting { [weak self] in
            guard let self else { return }
            self.queue.async {
                let url = writer.outputURL
                var s = finalStats
                if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber {
                    s.bytes = size.int64Value
                }
                let error: String? = writer.status == .failed ? (writer.error?.localizedDescription ?? "写入失败") : nil
                self.state = .idle
                self.reset()
                self.onEvent?(.finished(url, s, error: error))
            }
        }
    }

    // MARK: Private

    private func openWriter(format: CMFormatDescription, firstPTS: CMTime) -> Bool {
        guard let url = pendingURL else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
            writer.shouldOptimizeForNetworkUse = false

            let video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
            video.expectsMediaDataInRealTime = true
            guard writer.canAdd(video) else { throw NSError(domain: "ZCam", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法添加视频轨"]) }
            writer.add(video)

            var audio: AVAssetWriterInput?
            if includeAudio, let audioFormat, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat)?.pointee {
                let channels = Int(asbd.mChannelsPerFrame)
                var layout = AudioChannelLayout()
                layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: asbd.mSampleRate,
                    AVNumberOfChannelsKey: channels,
                    AVEncoderBitRateKey: channels == 1 ? 128_000 : 256_000,
                    AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
                ]
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: audioFormat)
                input.expectsMediaDataInRealTime = true
                if writer.canAdd(input) {
                    writer.add(input)
                    audio = input
                }
            }

            guard writer.startWriting() else {
                throw writer.error ?? NSError(domain: "ZCam", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法开始写入"])
            }
            writer.startSession(atSourceTime: firstPTS)

            self.writer = writer
            self.videoInput = video
            self.audioInput = audio
            self.videoFormat = format
            self.startPTS = firstPTS
            self.lastVideoPTS = .invalid
            state = .recording
            onEvent?(.started(url))
            return true
        } catch {
            state = .idle
            let failedURL = url
            let s = stats
            reset()
            try? FileManager.default.removeItem(at: failedURL)
            onEvent?(.finished(failedURL, s, error: "无法创建录制文件：\(error.localizedDescription)"))
            return false
        }
    }

    private func appendVideoNow(_ sample: CMSampleBuffer) {
        guard let videoInput else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        if lastVideoPTS.isValid {
            // Out-of-order or duplicate timestamps would make AVAssetWriter fail; skip them.
            guard CMTimeCompare(pts, lastVideoPTS) > 0 else { return }
            let delta = CMTimeGetSeconds(CMTimeSubtract(pts, lastVideoPTS))
            if delta > CMTimeGetSeconds(frameDuration) * 1.6 { stats.gaps += 1 }
        }
        if !pendingVideo.isEmpty || !videoInput.isReadyForMoreMediaData {
            pendingVideo.append(sample)
            lastVideoPTS = pts
            drain()
            return
        }
        if videoInput.append(sample) {
            lastVideoPTS = pts
            stats.videoFrames += 1
            stats.bytes += Int64(CMSampleBufferGetTotalSampleSize(sample))
            stats.duration = CMTimeGetSeconds(CMTimeSubtract(pts, startPTS)) + CMTimeGetSeconds(frameDuration)
        } else {
            failIfWriterFailed()
        }
    }

    private func drain() {
        if let videoInput {
            while !pendingVideo.isEmpty && videoInput.isReadyForMoreMediaData {
                let s = pendingVideo.removeFirst()
                if videoInput.append(s) {
                    stats.videoFrames += 1
                    stats.bytes += Int64(CMSampleBufferGetTotalSampleSize(s))
                    stats.duration = CMTimeGetSeconds(CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(s), startPTS)) + CMTimeGetSeconds(frameDuration)
                } else {
                    failIfWriterFailed()
                    return
                }
            }
        }
        if let audioInput {
            while !pendingAudio.isEmpty && audioInput.isReadyForMoreMediaData {
                let s = pendingAudio.removeFirst()
                if audioInput.append(s) {
                    stats.audioSamples += CMSampleBufferGetNumSamples(s)
                } else {
                    failIfWriterFailed()
                    return
                }
            }
        }
    }

    private func failIfWriterFailed() {
        guard let writer, writer.status == .failed, state == .recording else { return }
        let url = writer.outputURL
        let s = stats
        let message = writer.error?.localizedDescription ?? "写入失败"
        state = .idle
        // Do not call cancelWriting(): it deletes the file, while the fragments written so far are still playable.
        reset()
        onEvent?(.finished(url, s, error: "录制写入失败：\(message)"))
    }

    private func reset() {
        writer = nil
        videoInput = nil
        audioInput = nil
        videoFormat = nil
        pendingURL = nil
        startPTS = .invalid
        lastVideoPTS = .invalid
        pendingVideo.removeAll()
        pendingAudio.removeAll()
    }
}
