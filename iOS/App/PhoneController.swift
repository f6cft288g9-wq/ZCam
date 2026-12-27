import AVFoundation
import Combine
import UIKit

/// Orchestrates server ⇄ camera ⇄ encoder on the iPhone. Published properties are main-thread only.
final class PhoneController: ObservableObject, StreamServerDelegate {
    enum LinkState: Equatable {
        case starting
        case waiting
        case connected(usb: Bool)
    }

    @Published private(set) var linkState: LinkState = .starting
    @Published private(set) var listenerDetail = "正在启动…"
    @Published private(set) var macName = ""
    @Published private(set) var streaming = false
    @Published private(set) var streamDescription = ""
    @Published private(set) var recordingSince: Date?
    @Published private(set) var interruption: String?
    @Published private(set) var thermalState = ProcessInfo.processInfo.thermalState
    @Published private(set) var cameraAllowed = true
    @Published private(set) var micAllowed = true
    @Published private(set) var errorMessage: String?
    @Published var dimmed = false {
        didSet { applyDim() }
    }

    let server: StreamServer
    let camera = CameraController()
    let encoder = HEVCEncoder()

    private let control = DispatchQueue(label: "zcam.phone.control")
    private var statusTimer: Timer?
    private var savedBrightness: CGFloat?
    private var thermalObserver: NSObjectProtocol?
    private let stateLock = NSLock()
    private var lastMacMessage = Date()    // guarded by stateLock
    private var bitrateMbps = 50.0         // guarded by stateLock
    private var streamActive = false       // guarded by stateLock; gates media sending

    init() {
        server = StreamServer(serviceName: "Z录相机 · \(UIDevice.current.model)", advertise: true)
        server.delegate = self
        server.onNeedKeyframe = { [weak self] in self?.encoder.requestKeyframe() }

        encoder.onFrame = { [weak self] frame in
            guard let self, self.isStreamActive else { return }
            if let format = frame.format {
                self.server.sendVideoFormat(format)
            }
            self.server.sendVideoFrame(VideoFramePayload(ptsNanos: frame.ptsNanos, frameIndex: frame.index, data: frame.data), isKey: frame.isKey)
        }
        encoder.onError = { [weak self] message in
            self?.sendEvent(.warning, message)
        }
        camera.onVideo = { [weak self] pixelBuffer, pts in
            guard let self, self.isStreamActive else { return }
            self.encoder.encode(pixelBuffer, pts: pts)    // runs on camera.videoQueue
        }
        camera.onAudio = { [weak self] sample in
            guard let self, self.isStreamActive, let payload = AudioPCM.convert(sample) else { return }
            self.server.sendAudioFrame(payload)
        }
        camera.onEvent = { [weak self] event in
            self?.server.sendControl(.event, payload: JSONIO.encode(event))
        }
        camera.onInterruption = { [weak self] reason in
            DispatchQueue.main.async { self?.interruption = reason }
            if reason == nil { self?.encoder.requestKeyframe() }
        }
        camera.onNeedKeyframe = { [weak self] in
            self?.encoder.requestKeyframe()
        }
        thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.thermalState = ProcessInfo.processInfo.thermalState
        }
    }

    private var isStreamActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return streamActive
    }

    private func setStreamActive(_ value: Bool) {
        stateLock.lock()
        streamActive = value
        stateLock.unlock()
    }

    private func touchMacMessage() {
        stateLock.lock()
        lastMacMessage = Date()
        stateLock.unlock()
    }

    private func secondsSinceLastMacMessage() -> TimeInterval {
        stateLock.lock()
        let t = lastMacMessage
        stateLock.unlock()
        return Date().timeIntervalSince(t)
    }

    private func setBitrateMbps(_ value: Double) {
        stateLock.lock()
        bitrateMbps = value
        stateLock.unlock()
    }

    private func currentBitrateMbps() -> Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return bitrateMbps
    }

    // MARK: Lifecycle

    func start() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        CameraController.requestPermissions { [weak self] cam, mic in
            guard let self else { return }
            self.cameraAllowed = cam
            self.micAllowed = mic
            self.server.start()
        }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
    }

    func appBecameActive() {
        cameraAllowed = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        // The listener can be torn down while suspended; restarting it is harmless.
        server.start()
        camera.sessionQueue.async { self.camera.resumeIfNeeded() }
        encoder.requestKeyframe()
    }

    func appWillResignActive() {
        if dimmed { dimmed = false }
    }

    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    // MARK: StreamServerDelegate (server queue)

    func serverListenerStateChanged(_ server: StreamServer, listening: Bool, detail: String) {
        DispatchQueue.main.async {
            self.listenerDetail = detail
            if case .starting = self.linkState, listening { self.linkState = .waiting }
        }
    }

    func serverClientConnected(_ server: StreamServer, viaUSB: Bool) {
        touchMacMessage()
        let hello = HelloPayload(
            protocolVersion: ZCamConst.protocolVersion,
            appVersion: ZCamConst.appVersion,
            role: "phone",
            deviceName: UIDevice.current.name,
            deviceModel: DeviceNames.machineIdentifier(),
            osVersion: UIDevice.current.systemVersion
        )
        server.sendControl(.hello, payload: JSONIO.encode(hello))
        DispatchQueue.main.async {
            self.linkState = .connected(usb: viaUSB)
            self.errorMessage = nil
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    func serverClientDisconnected(_ server: StreamServer, reason: String) {
        setStreamActive(false)
        camera.sessionQueue.async {
            self.camera.stop()
            self.camera.videoQueue.async { self.encoder.invalidate() }
        }
        DispatchQueue.main.async {
            self.linkState = .waiting
            self.streaming = false
            self.recordingSince = nil
            self.macName = ""
            self.dimmed = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func server(_ server: StreamServer, didReceive message: WireMessage) {
        touchMacMessage()
        switch message.type {
        case .hello:
            if let hello = try? JSONIO.decode(HelloPayload.self, from: message.payload) {
                DispatchQueue.main.async { self.macName = hello.deviceName }
                if hello.protocolVersion != ZCamConst.protocolVersion {
                    sendEvent(.error, "版本不一致：Mac 端 v\(hello.protocolVersion)，iPhone 端 v\(ZCamConst.protocolVersion)")
                }
            }
        case .command:
            guard let envelope = try? JSONIO.decode(CommandEnvelope.self, from: message.payload) else { return }
            control.async { self.handle(envelope) }
        default:
            break
        }
    }

    // MARK: Commands (control queue)

    private func handle(_ envelope: CommandEnvelope) {
        switch envelope.command {
        case .startStream(let config):
            startStream(config, ackID: envelope.id)
        case .stopStream:
            setStreamActive(false)
            camera.sessionQueue.async {
                self.camera.stop()
                DispatchQueue.main.async { self.streaming = false }
                self.ack(envelope.id, nil)
            }
        case .updateBitrate(let mbps):
            setBitrateMbps(mbps)
            server.videoHighWaterBytes = max(4 * 1024 * 1024, Int(mbps * 1_000_000 / 8))
            camera.sessionQueue.async {
                let fps = self.camera.config?.preset.fps ?? 30
                self.encoder.configure(bitrateMbps: mbps, fps: fps)
                self.ack(envelope.id, nil)
            }
        case .forceKeyframe:
            encoder.requestKeyframe()
            ack(envelope.id, nil)
        case .setRecordingIndicator(let recording):
            if recording {
                camera.resetDropCounter()
                server.resetDropCounter()
            }
            DispatchQueue.main.async {
                if recording {
                    if self.recordingSince == nil { self.recordingSince = Date() }
                } else {
                    self.recordingSince = nil
                }
            }
            ack(envelope.id, nil)
        default:
            camera.sessionQueue.async {
                let error = self.camera.apply(envelope.command)
                self.ack(envelope.id, error)
            }
        }
    }

    private func startStream(_ config: CaptureConfig, ackID: UInt32) {
        setStreamActive(false)
        setBitrateMbps(config.bitrateMbps)
        encoder.configure(bitrateMbps: config.bitrateMbps, fps: config.preset.fps)
        encoder.reset()
        server.videoHighWaterBytes = max(4 * 1024 * 1024, Int(config.bitrateMbps * 1_000_000 / 8))
        server.resetDropCounter()
        camera.resetDropCounter()
        camera.sessionQueue.async {
            do {
                try self.camera.start(config)
                self.setStreamActive(true)
                self.encoder.requestKeyframe()
                DispatchQueue.main.async {
                    self.streaming = true
                    self.errorMessage = nil
                    self.streamDescription = "\(config.preset.label) · \(config.rotation.label) · \(Int(config.bitrateMbps)) Mbps"
                }
                self.ack(ackID, nil)
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    self.streaming = false
                    self.errorMessage = message
                }
                self.ack(ackID, message)
                self.sendEvent(.error, message)
            }
        }
    }

    private func ack(_ id: UInt32, _ error: String?) {
        server.sendControl(.ack, payload: JSONIO.encode(AckPayload(id: id, ok: error == nil, message: error)))
    }

    private func sendEvent(_ kind: DeviceEvent.Kind, _ message: String) {
        server.sendControl(.event, payload: JSONIO.encode(DeviceEvent(kind: kind, message: message)))
    }

    // MARK: Status (main → session queue)

    private func tick() {
        guard case .connected = linkState else { return }

        // Mac watchdog: the Mac sends a heartbeat every second.
        if secondsSinceLastMacMessage() > ZCamConst.heartbeatTimeout + 1 {
            server.disconnectClient(reason: "Mac 长时间没有响应")
            return
        }

        let device = UIDevice.current
        var base = DeviceStatus()
        base.batteryLevel = device.batteryLevel
        base.charging = device.batteryState == .charging || device.batteryState == .full
        base.thermalState = ProcessInfo.processInfo.thermalState.rawValue
        base.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        let mbps = currentBitrateMbps()

        camera.sessionQueue.async {
            var s = base
            self.camera.fill(&s)
            let frames = self.camera.takeFrameCount()
            let enc = self.encoder.takeStats()
            s.measuredFps = Double(frames) / 0.5
            s.encodedMbps = Double(enc.bytes * 8) / 0.5 / 1_000_000
            let snap = self.server.snapshot()
            s.queuedMs = snap.queuedMilliseconds(bitrateMbps: mbps)
            s.droppedNetworkFrames = snap.droppedVideoFrames
            self.server.sendControl(.status, payload: JSONIO.encode(s))
        }
    }

    // MARK: Dim mode

    private func applyDim() {
        if dimmed {
            if savedBrightness == nil { savedBrightness = UIScreen.main.brightness }
            UIScreen.main.brightness = 0.0
        } else if let saved = savedBrightness {
            UIScreen.main.brightness = saved
            savedBrightness = nil
        }
    }
}
