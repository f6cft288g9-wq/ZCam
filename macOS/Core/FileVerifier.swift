import AVFoundation
import CoreMedia
import Foundation

/// Reads a recorded file back and checks it is complete and continuous.
enum FileVerifier {
    struct Report {
        var ok = true
        var duration: Double = 0
        var width = 0
        var height = 0
        var codec = ""
        var colorPrimaries = ""
        var videoFrames = 0
        var keyframes = 0
        var firstIsKey = false
        var gaps = 0
        var maxGapMs: Double = 0
        var nominalFps: Double = 0
        var audioTrack = false
        var audioDuration: Double = 0
        var audioStartOffsetMs: Double = 0
        var problems: [String] = []

        var summary: String {
            var lines: [String] = []
            lines.append(ok ? "✅ 文件校验通过" : "❌ 文件校验发现问题")
            lines.append(String(format: "时长 %.3fs · %dx%d · %@ · %.2f fps · 色彩 %@", duration, width, height, codec, nominalFps, colorPrimaries))
            lines.append("视频帧 \(videoFrames)（关键帧 \(keyframes)，首帧\(firstIsKey ? "是" : "不是")关键帧）· 间隙 \(gaps) 处（最大 \(Int(maxGapMs)) ms）")
            if audioTrack {
                lines.append(String(format: "音轨 %.3fs · 相对视频起点偏移 %.1f ms", audioDuration, audioStartOffsetMs))
            } else {
                lines.append("无音轨")
            }
            lines += problems.map { "· \($0)" }
            return lines.joined(separator: "\n")
        }
    }

    static func verify(url: URL, expectAudio: Bool? = nil) -> Report {
        var report = Report()
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        report.duration = CMTimeGetSeconds(asset.duration)

        guard let video = asset.tracks(withMediaType: .video).first else {
            report.ok = false
            report.problems.append("没有视频轨，文件可能已损坏")
            return report
        }
        report.width = Int(video.naturalSize.width)
        report.height = Int(video.naturalSize.height)
        report.nominalFps = Double(video.nominalFrameRate)
        if let desc = (video.formatDescriptions.first).map({ $0 as! CMFormatDescription }) {
            let sub = CMFormatDescriptionGetMediaSubType(desc)
            report.codec = fourCC(sub)
            if let prim = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String {
                report.colorPrimaries = prim.contains("709") ? "Rec.709" : prim
            } else {
                report.colorPrimaries = "未标记"
            }
        }

        do {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: video, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else {
                throw reader.error ?? NSError(domain: "ZCam", code: 3)
            }
            var last: CMTime = .invalid
            var firstPTS: CMTime = .invalid
            let frameDur = report.nominalFps > 0 ? 1.0 / report.nominalFps : 1.0 / 30
            while let sample = output.copyNextSampleBuffer() {
                let count = CMSampleBufferGetNumSamples(sample)
                guard count > 0 else { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                var isKey = true
                if let att = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
                   let notSync = att.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
                    isKey = !notSync
                }
                if report.videoFrames == 0 {
                    report.firstIsKey = isKey
                    firstPTS = pts
                }
                if isKey { report.keyframes += 1 }
                if last.isValid {
                    let delta = CMTimeGetSeconds(CMTimeSubtract(pts, last))
                    if delta > frameDur * 1.6 {
                        report.gaps += 1
                        report.maxGapMs = max(report.maxGapMs, delta * 1000)
                    }
                }
                last = pts
                report.videoFrames += count
            }
            if reader.status == .failed {
                report.ok = false
                report.problems.append("读取中断：\(reader.error?.localizedDescription ?? "未知错误")")
            }

            if let audio = asset.tracks(withMediaType: .audio).first {
                report.audioTrack = true
                report.audioDuration = CMTimeGetSeconds(audio.timeRange.duration)
                if firstPTS.isValid {
                    report.audioStartOffsetMs = (CMTimeGetSeconds(audio.timeRange.start) - CMTimeGetSeconds(video.timeRange.start)) * 1000
                }
            }
        } catch {
            report.ok = false
            report.problems.append("无法读取：\(error.localizedDescription)")
        }

        if !report.firstIsKey {
            report.ok = false
            report.problems.append("首帧不是关键帧，开头可能花屏")
        }
        if report.gaps > 0 {
            report.problems.append("画面有 \(report.gaps) 处时间间隙（可能是传输丢帧）")
        }
        if let expectAudio, expectAudio, !report.audioTrack {
            report.ok = false
            report.problems.append("缺少音轨")
        }
        if report.audioTrack, abs(report.audioDuration - report.duration) > 0.5 {
            report.problems.append(String(format: "音轨时长与视频相差 %.2fs", report.audioDuration - report.duration))
        }
        return report
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((code >> $0) & 0xFF))) }
        return String(chars)
    }
}
