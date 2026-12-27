import AVFoundation
import CoreMedia
import Foundation

enum ConnectionState: Equatable {
    case searching(String)
    case connecting(String)
    case connected(transport: Transport, name: String)
    case incompatible(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

struct RecordingInfo: Equatable {
    enum Phase: Equatable {
        case idle
        case starting
        case recording
        case suspended(String)
        case finishing
    }

    var phase: Phase = .idle
    var fileURL: URL?
    var part = 1
    var duration: Double = 0
    var bytes: Int64 = 0
    var gaps = 0

    var isBusy: Bool { phase != .idle }
}

struct CoreSnapshot {
    var connection: ConnectionState = .searching("正在查找 iPhone…")
    var devices: [DeviceEntry] = []
    var selectedDeviceID: String?
    var deviceTitle = ""
    var status: DeviceStatus?
    var videoWidth = 0
    var videoHeight = 0
    var receivingVideo = false
    var receiveFps: Double = 0
    var receiveMbps: Double = 0
    var audioLevel: Float = -90
    var transportLostFrames = 0
    var recording = RecordingInfo()
    var freeBytes: Int64 = 0
    var saveFolder: URL?
}

enum CoreNotice {
    case info(String)
    case warning(String)
    case error(String)
    case fileSaved(URL, String, ok: Bool)
}

/// Owns the connection, live preview feed and recording. Everything runs on `queue`.
final class SessionController: PhoneLinkDelegate {
    let queue = DispatchQueue(label: "zcam.core", qos: .userInteractive)
    private(set) lazy var connections = ConnectionManager(queue: queue)
    private lazy var recorder = Recorder(queue: queue)

    // Outputs (called on `queue`)
    var onSnapshot: ((CoreSnapshot) -> Void)?
    var onNotice: ((CoreNotice) -> Void)?
    var previewSink: ((CMSampleBuffer) -> Void)?
    var onPreviewReset: (() -> Void)?

    // Settings (queue confined; set through the methods below)
    private var config = CaptureConfig()
    private var autoResume = true
    private var saveFolder: URL

    // Connection
    private var link: PhoneLink?
    private var linkEntry: DeviceEntry?
    private var handshakeDone = false
    private var connection: ConnectionState = .searching("正在查找 iPhone…")
    private var devices: [DeviceEntry] = []
    private var status: DeviceStatus?
    private var hello: HelloPayload?

    // Media
    private var formatPayload: VideoFormatPayload?
    private var formatDesc: CMVideoFormatDescription?
    private var audioKey: (rate: UInt32, channels: UInt8)?
    private var audioFormat: CMAudioFormatDescription?
    private var lastVideoTime = Date.distantPast
    private var framesThisSecond = 0
    private var bytesThisSecond = 0
    private var receiveFps: Double = 0
    private var receiveMbps: Double = 0
    private var audioPeak: Float = -90
    private var audioLevel: Float = -90
    private var lastFrameIndex: UInt64?
    private var transportLostFrames = 0

    // Recording
    private var wantRecording = false
    private var recording = RecordingInfo()
    private var baseName = ""
    private var doneDuration: Double = 0
    private var doneBytes: Int64 = 0
    private var doneGaps = 0
    private var segmentReason: String?
    private var sleepActivity: NSObjectProtocol?
    private var freeBytes: Int64 = 0
    private var lowSpaceWarned = false

    private var fastTimer: DispatchSourceTimer?
    private var slowTimer: DispatchSourceTimer?
    private var probingUSB = false
    private var nextUSBProbe = Date.distantPast

    static let minFreeBytesToStart: Int64 = 5 * 1_000_000_000
    static let minFreeBytesWhileRecording: Int64 = 3 * 1_000_000_000

    init(saveFolder: URL) {
        self.saveFolder = saveFolder
    }

    // MARK: Public API (thread-safe)

    func start(config: CaptureConfig, autoResume: Bool) {
        queue.async {
            self.config = config
            self.autoResume = autoResume
            self.setUpConnections()
            self.connections.start()
            self.startTimers()
            self.refreshFreeSpace()
            self.publish()
        }
    }

    func updateConfig(_ newConfig: CaptureConfig) {
        queue.async {
            let old = self.config
            guard old != newConfig else { return }
            if self.recording.isBusy && old.requiresRestart(comparedTo: newConfig) {
                self.onNotice?(.warning("录制中不能更改分辨率、方向或声音设置，请先停止录制"))
                self.publish()
                return
            }
            self.config = newConfig
            guard self.handshakeDone, let link = self.link else { return }
            if old.requiresRestart(comparedTo: newConfig) {
                self.resetVideoFormat()
                link.send(.startStream(config: newConfig))
            } else if old.bitrateMbps != newConfig.bitrateMbps {
                link.send(.updateBitrate(mbps: newConfig.bitrateMbps))
            }
        }
    }

    func setAutoResume(_ value: Bool) {
        queue.async { self.autoResume = value }
    }

    func setSaveFolder(_ url: URL) {
        queue.async {
            self.saveFolder = url
            self.refreshFreeSpace()
            self.publish()
        }
    }

    func send(_ command: CameraCommand) {
        queue.async { self.link?.send(command) }
    }

    func selectDevice(_ id: String?) {
        queue.async {
            if case .incompatible = self.connection {
                self.connection = .searching("正在连接…")
            }
            self.connections.preferredDeviceID = id
            if let link = self.link, let id, link.identifier != id, !self.recording.isBusy {
                link.close(reason: "切换设备")
            }
            self.connections.connectNow()
            self.publish()
        }
    }

    func reconnect() {
        queue.async {
            if case .incompatible = self.connection {
                self.connection = .searching("正在重新连接…")
            }
            if let link = self.link, !self.recording.isBusy {
                link.close(reason: "手动重新连接")
            }
            self.connections.connectNow()
            self.publish()
        }
    }

    func startRecording() {
        queue.async { self.beginRecording() }
    }

    func stopRecording() {
        queue.async { self.endRecording(reason: nil) }
    }

    /// Finishes any recording synchronously-ish before quitting. Calls `completion` on `queue`.
    func shutdown(completion: @escaping () -> Void) {
        queue.async {
            if self.wantRecording || self.recorder.state != .idle {
                self.endRecording(reason: nil)
                self.waitForRecorderIdle(deadline: Date().addingTimeInterval(8), completion: completion)
            } else {
                completion()
            }
        }
    }

    // MARK: Connections

    private func setUpConnections() {
        connections.shouldConnect = { [weak self] in self?.link == nil }
        connections.onDevicesChanged = { [weak self] list in
            guard let self else { return }
            self.devices = list
            if list.isEmpty && self.link == nil {
                self.connection = .searching("请用 USB-C 数据线连接 iPhone，并打开 Z录相机")
            }
            self.publish()
        }
        connections.onConnecting = { [weak self] entry in
            guard let self, self.link == nil else { return }
            if case .incompatible = self.connection { return }
            self.connection = .connecting(entry.name)
            self.publish()
        }
        connections.onConnectFailed = { [weak self] _, message in
            guard let self, self.link == nil else { return }
            if case .incompatible = self.connection { return }
            self.connection = .searching(message)
            self.publish()
        }
        connections.onConnected = { [weak self] stream, entry in
            self?.attach(stream: stream, entry: entry)
        }
    }

    private func attach(stream: ByteStream, entry: DeviceEntry) {
        if let old = link { old.close(reason: "被新连接替换") }
        let newLink = PhoneLink(stream: stream, transport: entry.transport, identifier: entry.id, deliveryQueue: queue)
        newLink.delegate = self
        link = newLink
        linkEntry = entry
        handshakeDone = false
        if case .incompatible = connection {
            // keep incompatible notice until handshake succeeds
        } else {
            connection = .connecting(entry.name)
        }
        newLink.start()
        publish()
        queue.asyncAfter(deadline: .now() + 4) { [weak self, weak newLink] in
            guard let self, let newLink, newLink === self.link, !self.handshakeDone else { return }
            newLink.close(reason: "握手超时（iPhone 端没有响应）")
        }
    }

    // MARK: PhoneLinkDelegate (queue)

    func linkDidReceiveHello(_ link: PhoneLink, hello: HelloPayload) {
        guard link === self.link else { return }
        guard hello.protocolVersion == ZCamConst.protocolVersion else {
            connection = .incompatible("版本不一致：iPhone 端协议 v\(hello.protocolVersion)，Mac 端 v\(ZCamConst.protocolVersion)。请把两端更新到同一版本。")
            connections.backOff(link.identifier, seconds: 15)
            link.close(reason: "版本不一致")
            publish()
            return
        }
        self.hello = hello
        handshakeDone = true
        let title = DeviceNames.friendly(hello.deviceModel)
        connection = .connected(transport: link.transport, name: title)
        resetVideoFormat()
        link.send(.startStream(config: config))
        link.send(.setRecordingIndicator(recording: wantRecording))
        onNotice?(.info("已通过\(link.transport.label)连接 \(title)"))
        publish()
    }

    func link(_ link: PhoneLink, didReceiveFormat format: VideoFormatPayload) {
        guard link === self.link, format != formatPayload else { return }
        guard let desc = MediaAssembler.makeVideoFormat(format) else {
            onNotice?(.error("无法解析 iPhone 发送的视频格式"))
            return
        }
        let sizeChanged = formatPayload.map { $0.width != format.width || $0.height != format.height } ?? true
        formatPayload = format
        formatDesc = desc
        if sizeChanged { onPreviewReset?() }
        if recorder.state == .recording && !recorder.formatMatches(desc) {
            segment(reason: "视频格式变化，自动新建分段")
        }
    }

    func link(_ link: PhoneLink, didReceiveVideo frame: VideoFramePayload, isKey: Bool) {
        guard link === self.link, let desc = formatDesc, let fmt = formatPayload,
              let block = MediaAssembler.makeBlockBuffer(frame.data) else { return }
        lastVideoTime = Date()
        framesThisSecond += 1
        bytesThisSecond += frame.data.count
        if let last = lastFrameIndex, frame.frameIndex > last + 1 {
            // Encoder produced frames that never arrived (dropped by the sender under back-pressure).
            transportLostFrames += Int(frame.frameIndex - last - 1)
        }
        lastFrameIndex = frame.frameIndex

        if let preview = MediaAssembler.makeVideoSample(block: block, format: desc, ptsNanos: frame.ptsNanos, fps: fmt.fps, isKey: isKey, displayImmediately: true) {
            previewSink?(preview)
        }

        // Resume a suspended recording once frames flow again.
        if wantRecording && recorder.state == .idle {
            beginPart(recording.part + 1)
        }
        if recorder.isActive,
           let sample = MediaAssembler.makeVideoSample(block: block, format: desc, ptsNanos: frame.ptsNanos, fps: fmt.fps, isKey: isKey, displayImmediately: false) {
            recorder.appendVideo(sample, isKey: isKey)
        }
    }

    func link(_ link: PhoneLink, didReceiveAudio frame: AudioFramePayload) {
        guard link === self.link else { return }
        if audioKey == nil || audioKey!.rate != frame.sampleRate || audioKey!.channels != frame.channels {
            audioKey = (frame.sampleRate, frame.channels)
            audioFormat = MediaAssembler.makeAudioFormat(sampleRate: frame.sampleRate, channels: frame.channels)
        }
        audioPeak = max(audioPeak, MediaAssembler.peakDecibels(frame.pcm))
        guard let audioFormat else { return }
        recorder.audioFormat = audioFormat
        if recorder.state == .recording, config.audioEnabled,
           let sample = MediaAssembler.makeAudioSample(frame, format: audioFormat) {
            recorder.appendAudio(sample)
        }
    }

    func link(_ link: PhoneLink, didReceiveStatus status: DeviceStatus) {
        guard link === self.link else { return }
        let wasInterrupted = self.status?.interruption != nil
        self.status = status
        if let interruption = status.interruption, !wasInterrupted, recorder.state == .recording {
            segment(reason: "iPhone 画面中断（\(interruption)）")
        }
    }

    func link(_ link: PhoneLink, didReceiveAck ack: AckPayload) {
        guard link === self.link, !ack.ok else { return }
        onNotice?(.warning(ack.message ?? "iPhone 未能执行该操作"))
    }

    func link(_ link: PhoneLink, didReceiveEvent event: DeviceEvent) {
        guard link === self.link else { return }
        switch event.kind {
        case .info, .resumed: onNotice?(.info(event.message))
        case .warning, .interrupted: onNotice?(.warning(event.message))
        case .error: onNotice?(.error(event.message))
        }
    }

    func linkDidClose(_ link: PhoneLink, reason: String) {
        guard link === self.link else { return }
        self.link = nil
        linkEntry = nil
        handshakeDone = false
        status = nil
        hello = nil
        resetVideoFormat()
        connections.backOff(link.identifier, seconds: 1)
        if case .incompatible = connection {
            // keep the explanation visible
        } else {
            connection = .searching("连接断开：\(reason)。正在重新连接…")
        }
        if recorder.isActive {
            segment(reason: "iPhone 连接断开")
        }
        publish()
    }

    // MARK: Recording

    private func beginRecording() {
        guard !wantRecording else { return }
        guard handshakeDone, formatDesc != nil, Date().timeIntervalSince(lastVideoTime) < 2 else {
            onNotice?(.error("还没有收到 iPhone 画面，暂时不能录制"))
            return
        }
        do {
            try FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        } catch {
            onNotice?(.error("无法创建保存文件夹：\(error.localizedDescription)"))
            return
        }
        guard FileManager.default.isWritableFile(atPath: saveFolder.path) else {
            onNotice?(.error("保存文件夹不可写入，请换一个文件夹"))
            return
        }
        refreshFreeSpace()
        guard freeBytes >= Self.minFreeBytesToStart else {
            onNotice?(.error("磁盘剩余空间不足 5 GB，无法开始录制"))
            return
        }

        wantRecording = true
        lowSpaceWarned = false
        doneDuration = 0
        doneBytes = 0
        doneGaps = 0
        recording = RecordingInfo(phase: .starting, fileURL: nil, part: 1)
        baseName = makeBaseName()
        beginPart(1)
        if sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Z录相机 正在录制")
        }
        link?.send(.setRecordingIndicator(recording: true))
        publish()
    }

    private func beginPart(_ part: Int) {
        guard recorder.state == .idle else { return }
        let name = part == 1 ? baseName : "\(baseName)_part\(part)"
        let url = uniqueURL(name)
        recorder.onEvent = { [weak self] event in self?.handleRecorderEvent(event) }
        recorder.audioFormat = config.audioEnabled ? audioFormat : nil
        recorder.begin(url: url, part: part, includeAudio: config.audioEnabled, fps: formatPayload?.fps ?? config.preset.fps)
        recording.part = part
        recording.phase = .starting
        segmentReason = nil
        link?.send(.forceKeyframe)
    }

    /// Ends the current file but keeps the recording session alive (auto-resume).
    private func segment(reason: String) {
        guard wantRecording else { return }
        if !autoResume {
            endRecording(reason: reason)
            return
        }
        segmentReason = reason
        recording.phase = .suspended("\(reason)，恢复后自动续录")
        recorder.finish(reason: reason)
        onNotice?(.warning("\(reason)。已保存当前片段，恢复后将自动续录为新分段。"))
        publish()
    }

    private func endRecording(reason: String?) {
        guard wantRecording || recorder.state != .idle else { return }
        wantRecording = false
        if recorder.state == .idle {
            recording.phase = .idle
        } else {
            recording.phase = .finishing
            recorder.finish(reason: reason)
        }
        if let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
        link?.send(.setRecordingIndicator(recording: false))
        if let reason { onNotice?(.warning("录制已停止：\(reason)")) }
        publish()
    }

    private func handleRecorderEvent(_ event: Recorder.Event) {
        switch event {
        case .started(let url):
            recording.phase = .recording
            recording.fileURL = url
            publish()
        case .finished(let url, let stats, let error):
            doneDuration += stats.duration
            doneBytes += stats.bytes
            doneGaps += stats.gaps
            let wasSegmenting = segmentReason != nil
            if let error, stats.videoFrames == 0 {
                if !wasSegmenting { onNotice?(.error(error)) }
            } else if let error {
                onNotice?(.error(error))
            }
            if stats.videoFrames > 0 {
                verifyInBackground(url: url, expectAudio: config.audioEnabled && audioFormat != nil)
            }
            if wantRecording {
                if error != nil && !wasSegmenting && stats.videoFrames > 0 {
                    // Genuine write failure (e.g. disk error): stop instead of looping.
                    endRecording(reason: "写入出错")
                } else if case .suspended = recording.phase {
                    // keep waiting for frames to resume
                } else {
                    recording.phase = .suspended("等待画面恢复…")
                }
            } else {
                recording.phase = .idle
            }
            publish()
        }
    }

    private func verifyInBackground(url: URL, expectAudio: Bool) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report = FileVerifier.verify(url: url, expectAudio: expectAudio)
            self?.queue.async {
                self?.onNotice?(.fileSaved(url, report.summary, ok: report.ok))
            }
        }
    }

    private func waitForRecorderIdle(deadline: Date, completion: @escaping () -> Void) {
        if recorder.state == .idle || Date() > deadline {
            completion()
            return
        }
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.waitForRecorderIdle(deadline: deadline, completion: completion)
        }
    }

    private func makeBaseName() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        let suffix = config.rotation.isPortrait ? "_V" : ""
        return "CAM_\(f.string(from: Date()))_\(config.preset.rawValue)\(suffix)"
    }

    private func uniqueURL(_ name: String) -> URL {
        var url = saveFolder.appendingPathComponent(name).appendingPathExtension("mov")
        var n = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = saveFolder.appendingPathComponent("\(name)_\(n)").appendingPathExtension("mov")
            n += 1
        }
        return url
    }

    // MARK: Timers & housekeeping

    private func startTimers() {
        let fast = DispatchSource.makeTimerSource(queue: queue)
        fast.schedule(deadline: .now() + 0.25, repeating: 0.25)
        fast.setEventHandler { [weak self] in
            guard let self else { return }
            self.audioLevel = self.audioPeak
            self.audioPeak = -90
            self.publish()
        }
        fastTimer = fast
        fast.resume()

        let slow = DispatchSource.makeTimerSource(queue: queue)
        slow.schedule(deadline: .now() + 1, repeating: 1)
        slow.setEventHandler { [weak self] in self?.everySecond() }
        slowTimer = slow
        slow.resume()
    }

    private func everySecond() {
        receiveFps = Double(framesThisSecond)
        receiveMbps = Double(bytesThisSecond * 8) / 1_000_000
        framesThisSecond = 0
        bytesThisSecond = 0

        refreshFreeSpace()
        if wantRecording {
            if freeBytes < Self.minFreeBytesWhileRecording {
                endRecording(reason: "磁盘剩余空间不足 3 GB，已自动停止并保存")
            } else if freeBytes < 20 * 1_000_000_000 && !lowSpaceWarned {
                lowSpaceWarned = true
                onNotice?(.warning("磁盘剩余空间不足 20 GB，请注意"))
            }
            // Watchdog: frames stopped arriving although the link is still up.
            if recorder.state == .recording && Date().timeIntervalSince(lastVideoTime) > 3 {
                segment(reason: "超过 3 秒没有收到画面")
            }
        }

        // Prefer USB: hop from Wi-Fi to USB when idle, but only after a USB tunnel actually opened.
        if let link, link.transport == .wifi, !recording.isBusy, !probingUSB, Date() >= nextUSBProbe,
           connections.hasUSBDevice,
           connections.preferredDeviceID == nil || connections.preferredDeviceID?.hasPrefix("usb:") == true {
            probingUSB = true
            nextUSBProbe = Date().addingTimeInterval(3)
            connections.probeUSB { [weak self] stream, entry in
                guard let self else { return }
                self.probingUSB = false
                guard let stream, let entry else { return }
                guard let current = self.link, current.transport == .wifi, !self.recording.isBusy else {
                    stream.close(reason: "无需切换")
                    return
                }
                self.attach(stream: stream, entry: entry)
                current.close(reason: "已切换到 USB 有线连接")
            }
        }
    }

    private func refreshFreeSpace() {
        let values = try? saveFolder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let capacity = values?.volumeAvailableCapacityForImportantUsage {
            freeBytes = capacity
        } else {
            let parent = saveFolder.deletingLastPathComponent()
            freeBytes = (try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
        }
    }

    private func resetVideoFormat() {
        formatPayload = nil
        formatDesc = nil
        lastFrameIndex = nil
        onPreviewReset?()
    }

    private func publish() {
        var snap = CoreSnapshot()
        snap.connection = connection
        snap.devices = devices
        snap.selectedDeviceID = connections.preferredDeviceID ?? link?.identifier
        snap.deviceTitle = hello.map { DeviceNames.friendly($0.deviceModel) } ?? ""
        snap.status = status
        snap.videoWidth = formatPayload?.width ?? 0
        snap.videoHeight = formatPayload?.height ?? 0
        snap.receivingVideo = Date().timeIntervalSince(lastVideoTime) < 1.5
        snap.receiveFps = receiveFps
        snap.receiveMbps = receiveMbps
        snap.audioLevel = audioLevel
        snap.transportLostFrames = transportLostFrames
        var rec = recording
        let current = recorder.isActive ? recorder.stats : Recorder.Stats()
        rec.duration = doneDuration + current.duration
        rec.bytes = doneBytes + current.bytes
        rec.gaps = doneGaps + current.gaps
        snap.recording = rec
        snap.freeBytes = freeBytes
        snap.saveFolder = saveFolder
        onSnapshot?(snap)
    }
}
