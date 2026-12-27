import AVFoundation
import UIKit

/// Owns the AVCaptureSession and all camera controls.
/// - Session/device work happens on `sessionQueue`.
/// - Video frames are delivered on `videoQueue` (the encoder's queue), audio on `audioQueue`.
///
/// Lens architecture:
/// - By default (`autoMacro == false`), uses individual physical lenses (`builtInUltraWideCamera`,
///   `builtInWideAngleCamera`, `builtInTelephotoCamera`). Physical lenses support:
///     1. True manual focus (`setFocusModeLocked(lensPosition:)`)
///     2. True 50 Hz anti-flicker (`setExposureModeCustom` at 1/50 s or 1/100 s)
///     3. True optical telephoto even in indoor lighting, and zero unwanted macro jumps.
/// - When `autoMacro == true` is explicitly enabled, uses the virtual multi-camera (`builtInTripleCamera`
///   etc.) so iOS handles automatic close-up macro switching.
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    enum CameraError: Error, LocalizedError {
        case noCamera
        case cannotAddInput
        case cannotAddOutput
        case formatUnsupported(String)
        case notAuthorized

        var errorDescription: String? {
            switch self {
            case .noCamera: return "找不到后置摄像头"
            case .cannotAddInput: return "无法使用相机（可能被其他应用占用）"
            case .cannotAddOutput: return "无法创建视频输出"
            case .formatUnsupported(let s): return "这台设备不支持 \(s)"
            case .notAuthorized: return "没有相机权限，请在「设置 → Z录相机」中允许访问相机"
            }
        }
    }

    private struct LensInventory {
        let ultraWide: AVCaptureDevice?
        let wide: AVCaptureDevice?
        let tele: AVCaptureDevice?
        let virtual: AVCaptureDevice?
        let teleBase: Double   // display zoom of telephoto (e.g. 5.0 on iPhone 16 Pro, 3.0 on 15 Pro)

        static func discover() -> LensInventory {
            let ultraWide = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
            let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            let tele = AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
            let virtualTypes: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera]
            let virtual = virtualTypes.compactMap { AVCaptureDevice.default($0, for: .video, position: .back) }.first

            var teleBase = 2.0
            if let v = virtual, tele != nil {
                let mult = CameraController.virtualZoomMultiplier(v)
                let factors = v.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue * mult }
                if let last = factors.last, last > 1.2 {
                    teleBase = (last * 10).rounded() / 10
                }
            }
            return LensInventory(ultraWide: ultraWide, wide: wide, tele: tele, virtual: virtual, teleBase: teleBase)
        }

        func baseZoom(for dev: AVCaptureDevice) -> Double {
            if dev.isVirtualDevice { return CameraController.virtualZoomMultiplier(dev) }
            switch dev.deviceType {
            case .builtInUltraWideCamera: return 0.5
            case .builtInTelephotoCamera: return teleBase
            default: return 1.0
            }
        }

        func physicalDevice(forDisplayZoom z: Double) -> (device: AVCaptureDevice, base: Double)? {
            if z < 0.99, let ultraWide {
                return (ultraWide, 0.5)
            }
            if let tele, z >= teleBase - 0.05 {
                return (tele, teleBase)
            }
            if let wide {
                return (wide, 1.0)
            }
            if let fallback = ultraWide ?? tele ?? virtual {
                return (fallback, baseZoom(for: fallback))
            }
            return nil
        }

        var stops: [Double] {
            var s: [Double] = []
            if ultraWide != nil { s.append(0.5) }
            if wide != nil {
                s.append(1.0)
                if let w = wide, w.maxAvailableVideoZoomFactor >= 2.0 { s.append(2.0) }
            }
            if tele != nil { s.append(teleBase) }
            if s.isEmpty { s = [1.0] }
            var unique: [Double] = []
            for v in s.sorted() where !unique.contains(where: { abs($0 - v) < 0.05 }) {
                unique.append((v * 10).rounded() / 10)
            }
            return unique
        }

        var minDisplayZoom: Double { ultraWide != nil ? 0.5 : 1.0 }

        var maxDisplayZoom: Double {
            if let tele {
                return min(15.0, teleBase * Double(tele.maxAvailableVideoZoomFactor))
            }
            if let wide {
                return min(15.0, Double(wide.maxAvailableVideoZoomFactor))
            }
            if let virtual {
                return min(15.0, Double(virtual.maxAvailableVideoZoomFactor) * CameraController.virtualZoomMultiplier(virtual))
            }
            return 5.0
        }
    }

    let sessionQueue = DispatchQueue(label: "zcam.camera.session", qos: .userInitiated)
    let videoQueue = DispatchQueue(label: "zcam.camera.video", qos: .userInteractive)
    let audioQueue = DispatchQueue(label: "zcam.camera.audio", qos: .userInteractive)

    var onVideo: ((CVPixelBuffer, CMTime) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onEvent: ((DeviceEvent) -> Void)?
    var onInterruption: ((String?) -> Void)?
    var onNeedKeyframe: (() -> Void)?

    private let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private lazy var inventory = LensInventory.discover()
    private var device: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?

    // sessionQueue state
    private(set) var config: CaptureConfig?
    private var wantRunning = false
    private var autoMacro = false
    private var targetDisplayZoom: Double = 1.0
    private var exposureWanted: ExposureMode = .continuous
    private var whiteBalanceWanted: WhiteBalanceMode = .continuous
    private var antiFlickerBaseISO: Float = 0
    private var antiFlickerEV: Float = 0
    private var torchLevel: Float = 0
    private(set) var interruption: String?
    private var observers: [NSObjectProtocol] = []
    private var pressureObservation: NSKeyValueObservation?

    // Stats (lock protected)
    private let statsLock = NSLock()
    private var framesSinceStats = 0
    private var droppedTotal = 0

    override init() {
        super.init()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] note in
            self?.sessionQueue.async { self?.handleInterruption(note) }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.sessionQueue.async { self?.handleInterruptionEnded() }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            self?.sessionQueue.async { self?.handleRuntimeError(note) }
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: Permissions

    static func requestPermissions(completion: @escaping (_ camera: Bool, _ mic: Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { cam in
            AVCaptureDevice.requestAccess(for: .audio) { mic in
                DispatchQueue.main.async { completion(cam, mic) }
            }
        }
    }

    // MARK: Start / stop (sessionQueue)

    /// Configures and starts capture. Must be called on `sessionQueue`.
    func start(_ newConfig: CaptureConfig) throws {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw CameraError.notAuthorized }
        try configure(newConfig)
        config = newConfig
        wantRunning = true
        if !session.isRunning {
            session.startRunning()   // blocking; fine on sessionQueue
        }
        if !session.isRunning && interruption == nil {
            throw CameraError.cannotAddInput
        }
    }

    /// Must be called on `sessionQueue`.
    func stop() {
        wantRunning = false
        if let device, device.hasTorch, device.torchMode != .off, (try? device.lockForConfiguration()) != nil {
            device.torchMode = .off
            device.unlockForConfiguration()
        }
        torchLevel = 0
        if session.isRunning { session.stopRunning() }
    }

    var isRunning: Bool { session.isRunning }

    // MARK: Configuration

    private func pickInitialDevice() -> AVCaptureDevice? {
        if autoMacro, let v = inventory.virtual { return v }
        return inventory.physicalDevice(forDisplayZoom: targetDisplayZoom)?.device ?? inventory.virtual
    }

    private func configure(_ cfg: CaptureConfig) throws {
        guard let targetDev = pickInitialDevice() else { throw CameraError.noCamera }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        session.automaticallyConfiguresApplicationAudioSession = true

        if !session.outputs.contains(videoOutput) {
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            guard session.canAddOutput(videoOutput) else { throw CameraError.cannotAddOutput }
            session.addOutput(videoOutput)
        }

        if device !== targetDev {
            try swapVideoDeviceLocked(to: targetDev, cfg: cfg, resetControls: true)
        } else {
            try configureDeviceProperties(targetDev, cfg: cfg, resetControls: true)
        }

        // Audio
        if cfg.audioEnabled, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            if audioInput == nil, let mic = AVCaptureDevice.default(for: .audio), let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
                session.addInput(input)
                audioInput = input
            }
            if !session.outputs.contains(audioOutput), session.canAddOutput(audioOutput) {
                audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
                session.addOutput(audioOutput)
            }
        } else {
            if let input = audioInput {
                session.removeInput(input)
                audioInput = nil
            }
            if session.outputs.contains(audioOutput) { session.removeOutput(audioOutput) }
        }

        applyVideoConnectionSettings(cfg)
    }

    /// Switches active camera device while preserving streaming settings. Must be called inside `beginConfiguration`/`commitConfiguration`.
    private func swapVideoDeviceLocked(to newDev: AVCaptureDevice, cfg: CaptureConfig, resetControls: Bool) throws {
        // Verify format BEFORE removing the current working input so a failed switch leaves the camera intact.
        guard Self.selectFormat(newDev, width: cfg.preset.width, height: cfg.preset.height, fps: cfg.preset.fps) != nil else {
            throw CameraError.formatUnsupported("\(activeLensName(newDev)) 不支持 \(cfg.preset.label)")
        }

        let oldInput = videoInput
        let oldDev = device
        if let oldDev, oldDev.hasTorch, oldDev.torchMode != .off, (try? oldDev.lockForConfiguration()) != nil {
            oldDev.torchMode = .off
            oldDev.unlockForConfiguration()
        }
        if let oldInput { session.removeInput(oldInput) }

        do {
            let newInput = try AVCaptureDeviceInput(device: newDev)
            guard session.canAddInput(newInput) else { throw CameraError.cannotAddInput }
            session.addInput(newInput)
            videoInput = newInput
            device = newDev
        } catch {
            // Roll back so capture stays alive
            if let oldInput, session.canAddInput(oldInput) { session.addInput(oldInput) }
            throw error
        }

        pressureObservation = newDev.observe(\.systemPressureState, options: [.new]) { [weak self] dev, _ in
            let level = dev.systemPressureState.level
            if level == .serious || level == .critical {
                self?.onEvent?(DeviceEvent(kind: .warning, message: "iPhone 温度偏高（系统压力：\(level == .critical ? "严重" : "较高")），建议降低到 4K 30fps 或取下手机壳"))
            }
        }

        try configureDeviceProperties(newDev, cfg: cfg, resetControls: resetControls)
    }

    private func configureDeviceProperties(_ dev: AVCaptureDevice, cfg: CaptureConfig, resetControls: Bool) throws {
        guard let format = Self.selectFormat(dev, width: cfg.preset.width, height: cfg.preset.height, fps: cfg.preset.fps) else {
            throw CameraError.formatUnsupported(cfg.preset.label)
        }

        do {
            try dev.lockForConfiguration()
        } catch {
            throw CameraError.cannotAddInput
        }
        defer { dev.unlockForConfiguration() }

        dev.activeFormat = format
        if format.supportedColorSpaces.contains(.sRGB) {
            dev.activeColorSpace = .sRGB
        }
        if format.isVideoHDRSupported {
            dev.automaticallyAdjustsVideoHDREnabled = false
            dev.isVideoHDREnabled = false
        }
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(cfg.preset.fps))
        dev.activeVideoMinFrameDuration = frameDuration
        dev.activeVideoMaxFrameDuration = frameDuration

        if dev.isFocusModeSupported(.continuousAutoFocus) {
            if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
            dev.focusMode = .continuousAutoFocus
        }
        if dev.isSmoothAutoFocusSupported { dev.isSmoothAutoFocusEnabled = true }
        dev.isSubjectAreaChangeMonitoringEnabled = false

        if resetControls {
            exposureWanted = .continuous
            whiteBalanceWanted = .continuous
            antiFlickerEV = 0
            if dev.isExposureModeSupported(.continuousAutoExposure) {
                if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                dev.exposureMode = .continuousAutoExposure
            }
            dev.setExposureTargetBias(0, completionHandler: nil)
            if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                dev.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        } else {
            // Re-apply exposure / WB / torch state onto the newly selected lens
            switch exposureWanted {
            case .continuous:
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            case .locked:
                if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
            case .antiFlicker50:
                if dev.isExposureModeSupported(.custom) {
                    applyAntiFlickerLocked(dev, preserveEV: false)
                } else if dev.isExposureModeSupported(.continuousAutoExposure) {
                    exposureWanted = .continuous
                    dev.exposureMode = .continuousAutoExposure
                }
            }
            switch whiteBalanceWanted {
            case .continuous:
                if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
            case .locked:
                if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
            }
            if torchLevel > 0.001, dev.hasTorch, dev.isTorchAvailable {
                try? dev.setTorchModeOn(level: min(max(torchLevel, 0.02), AVCaptureDevice.maxAvailableTorchLevel))
            }
        }

        if dev.isVirtualDevice, dev.constituentDevices.count > 1 {
            dev.setPrimaryConstituentDeviceSwitchingBehavior(autoMacro ? .auto : .restricted,
                                                             restrictedSwitchingBehaviorConditions: autoMacro ? [] : .videoZoomChanged)
        }

        let rawZoom = targetDisplayZoom / inventory.baseZoom(for: dev)
        dev.videoZoomFactor = CGFloat(min(max(rawZoom, Double(dev.minAvailableVideoZoomFactor)), Double(dev.maxAvailableVideoZoomFactor)))
    }

    private func applyVideoConnectionSettings(_ cfg: CaptureConfig) {
        if let connection = videoOutput.connection(with: .video) {
            let angle = CGFloat(cfg.rotation.rawValue)
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = cfg.stabilization ? .standard : .off
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
    }

    private func switchActiveDevice(to newDev: AVCaptureDevice) -> String? {
        guard let cfg = config else { return "相机尚未启动" }
        guard device !== newDev else { return nil }
        session.beginConfiguration()
        var failure: String?
        do {
            try swapVideoDeviceLocked(to: newDev, cfg: cfg, resetControls: false)
            applyVideoConnectionSettings(cfg)
        } catch {
            failure = error.localizedDescription
        }
        session.commitConfiguration()
        if failure == nil {
            onNeedKeyframe?()
        }
        return failure
    }

    static func selectFormat(_ dev: AVCaptureDevice, width: Int, height: Int, fps: Int) -> AVCaptureDevice.Format? {
        let target = Double(fps)
        let candidates = dev.formats.filter { f in
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard Int(dims.width) == width, Int(dims.height) == height else { return false }
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            guard sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return false }
            return f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= target && target <= $0.maxFrameRate }
        }
        // Prefer 420v (video range), sRGB capable, non-binned, and the lowest max frame rate that still covers the target.
        return candidates.min { a, b in
            func score(_ f: AVCaptureDevice.Format) -> (Int, Int, Int, Double) {
                let videoRange = CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 0 : 1
                let srgb = f.supportedColorSpaces.contains(.sRGB) ? 0 : 1
                let binned = f.isVideoBinned ? 1 : 0
                let maxRate = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
                return (videoRange, srgb, binned, maxRate)
            }
            return score(a) < score(b)
        }
    }

    // MARK: Commands (sessionQueue)

    /// Applies a camera command. Returns an error message on failure.
    func apply(_ command: CameraCommand) -> String? {
        guard var dev = device else { return "相机尚未启动" }

        switch command {
        case .setZoom(let factor, let smooth):
            let clampedDisplay = min(max(factor, inventory.minDisplayZoom), inventory.maxDisplayZoom)
            targetDisplayZoom = clampedDisplay
            if !autoMacro, let pick = inventory.physicalDevice(forDisplayZoom: clampedDisplay) {
                if pick.device !== dev {
                    if let err = switchActiveDevice(to: pick.device) { return err }
                    return nil
                }
            }
            do { try dev.lockForConfiguration() } catch { return "相机正忙，请稍后再试" }
            defer { dev.unlockForConfiguration() }
            let raw = clampedDisplay / inventory.baseZoom(for: dev)
            let clamped = CGFloat(min(max(raw, Double(dev.minAvailableVideoZoomFactor)), Double(dev.maxAvailableVideoZoomFactor)))
            if smooth {
                dev.ramp(toVideoZoomFactor: clamped, withRate: 8)
            } else {
                if dev.isRampingVideoZoom { dev.cancelVideoZoomRamp() }
                dev.videoZoomFactor = clamped
            }
            return nil

        case .setAutoMacro(let enabled):
            guard autoMacro != enabled else { return nil }
            autoMacro = enabled
            if enabled {
                guard let v = inventory.virtual else {
                    autoMacro = false
                    return "这台设备不支持自动微距切换"
                }
                if let err = switchActiveDevice(to: v) {
                    autoMacro = false
                    return err
                }
            } else if let pick = inventory.physicalDevice(forDisplayZoom: targetDisplayZoom) {
                if let err = switchActiveDevice(to: pick.device) { return err }
            }
            return nil

        case .setLensPosition(let position):
            // Virtual multi-camera doesn't support manual lensPosition; switch to the physical lens automatically.
            if dev.isVirtualDevice, let pick = inventory.physicalDevice(forDisplayZoom: targetDisplayZoom) {
                autoMacro = false
                if let err = switchActiveDevice(to: pick.device) { return err }
                dev = pick.device
            }
            do { try dev.lockForConfiguration() } catch { return "相机正忙，请稍后再试" }
            defer { dev.unlockForConfiguration() }
            guard dev.isLockingFocusWithCustomLensPositionSupported else { return "当前镜头不支持手动对焦" }
            dev.setFocusModeLocked(lensPosition: min(max(position, 0), 1), completionHandler: nil)
            return nil

        case .setExposureMode(let mode):
            if mode == .antiFlicker50, dev.isVirtualDevice, let pick = inventory.physicalDevice(forDisplayZoom: targetDisplayZoom) {
                // Virtual multi-camera doesn't support custom exposure; automatically drop into the matching physical lens.
                autoMacro = false
                if let err = switchActiveDevice(to: pick.device) { return err }
                dev = pick.device
            }
            do { try dev.lockForConfiguration() } catch { return "相机正忙，请稍后再试" }
            defer { dev.unlockForConfiguration() }
            switch mode {
            case .continuous:
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                dev.setExposureTargetBias(0, completionHandler: nil)
            case .locked:
                if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
            case .antiFlicker50:
                guard dev.isExposureModeSupported(.custom) else { return "当前镜头不支持手动曝光" }
                applyAntiFlickerLocked(dev, preserveEV: false)
            }
            exposureWanted = mode
            return nil

        default:
            break
        }

        do {
            try dev.lockForConfiguration()
        } catch {
            return "相机正忙，请稍后再试"
        }
        defer { dev.unlockForConfiguration() }

        switch command {
        case .focusAt(let x, let y):
            let p = sensorPoint(fromOutput: CGPoint(x: x, y: y))
            if dev.isFocusPointOfInterestSupported && dev.isFocusModeSupported(.autoFocus) {
                dev.focusPointOfInterest = p
                dev.focusMode = .autoFocus   // focuses once, then stays locked
            }
            if exposureWanted == .continuous, dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = p
                dev.exposureMode = .continuousAutoExposure
            }

        case .setFocusMode(let mode):
            switch mode {
            case .continuous:
                if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            case .locked:
                if dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
            }

        case .setExposureBias(let ev):
            if exposureWanted == .antiFlicker50 && dev.exposureMode == .custom {
                antiFlickerEV = min(max(ev, -3), 3)
                let iso = clampISO(dev, antiFlickerBaseISO * powf(2, antiFlickerEV))
                dev.setExposureModeCustom(duration: AVCaptureDevice.currentExposureDuration, iso: iso, completionHandler: nil)
            } else {
                let clamped = min(max(ev, dev.minExposureTargetBias), dev.maxExposureTargetBias)
                dev.setExposureTargetBias(clamped, completionHandler: nil)
            }

        case .setWhiteBalance(let mode):
            whiteBalanceWanted = mode
            switch mode {
            case .continuous:
                if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
            case .locked:
                if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
            }

        case .setTorch(let level):
            guard dev.hasTorch else { return "这个镜头没有补光灯" }
            guard dev.isTorchAvailable else { return "补光灯暂时不可用（可能温度过高）" }
            if level <= 0.001 {
                dev.torchMode = .off
                torchLevel = 0
            } else {
                let value = min(max(level, 0.02), AVCaptureDevice.maxAvailableTorchLevel)
                do {
                    try dev.setTorchModeOn(level: value)
                    torchLevel = value
                } catch {
                    return "补光灯开启失败：\(error.localizedDescription)"
                }
            }

        case .startStream, .stopStream, .updateBitrate, .forceKeyframe, .setRecordingIndicator,
             .setZoom, .setAutoMacro, .setLensPosition, .setExposureMode:
            break
        }
        return nil
    }

    /// Must be called while `dev.lockForConfiguration()` is held.
    private func applyAntiFlickerLocked(_ dev: AVCaptureDevice, preserveEV: Bool) {
        let fps = Double(config?.preset.fps ?? 30)
        let format = dev.activeFormat
        let minD = CMTimeGetSeconds(format.minExposureDuration)
        let maxD = min(CMTimeGetSeconds(format.maxExposureDuration), 1.0 / fps)
        let currentDur = max(minD, CMTimeGetSeconds(dev.exposureDuration))
        let currentISO = max(format.minISO, dev.iso)

        // 50 Hz mains flickers at 100 Hz (1/100 s period).
        // At 30 fps prefer 1/50 s, falling back to 1/100 s if the scene is bright so highlights don't clip.
        // At 60 fps 1/100 s is the longest exact multiple that fits in a 1/60 s frame.
        var target = fps > 50 ? 1.0 / 100.0 : 1.0 / 50.0
        if target > maxD { target = 1.0 / 100.0 }
        if fps <= 50 && Double(currentISO) * currentDur / target < Double(format.minISO) && (1.0 / 100.0) >= minD {
            target = 1.0 / 100.0
        }
        let duration = min(max(target, minD), maxD)
        let computedISO = clampISO(dev, Float(Double(currentISO) * currentDur / duration))
        antiFlickerBaseISO = computedISO
        if !preserveEV { antiFlickerEV = 0 }
        let appliedISO = clampISO(dev, antiFlickerBaseISO * powf(2, antiFlickerEV))
        dev.setExposureModeCustom(duration: CMTime(seconds: duration, preferredTimescale: 1_000_000), iso: appliedISO, completionHandler: nil)
    }

    // MARK: Status (sessionQueue)

    func fill(_ s: inout DeviceStatus) {
        s.streaming = session.isRunning && interruption == nil
        s.interruption = interruption
        s.config = config
        guard let dev = device else { return }
        let base = inventory.baseZoom(for: dev)
        s.cameraName = dev.localizedName
        s.zoom = Double(dev.videoZoomFactor) * base
        s.minZoom = inventory.minDisplayZoom
        s.maxZoom = inventory.maxDisplayZoom
        s.lensStops = inventory.stops
        s.activeLens = activeLensName(dev)
        s.autoMacro = autoMacro
        s.focusMode = dev.focusMode == .continuousAutoFocus ? .continuous : .locked
        s.lensPosition = dev.lensPosition
        s.exposureMode = exposureWanted
        s.iso = dev.iso
        s.exposureDuration = CMTimeGetSeconds(dev.exposureDuration)
        s.exposureBias = exposureWanted == .antiFlicker50 ? antiFlickerEV : dev.exposureTargetBias
        s.minExposureBias = max(-3, dev.minExposureTargetBias)
        s.maxExposureBias = min(3, dev.maxExposureTargetBias)
        s.whiteBalanceMode = dev.whiteBalanceMode == .locked ? .locked : .continuous
        s.torchAvailable = dev.hasTorch
        s.torchLevel = dev.torchMode == .on ? torchLevel : 0

        statsLock.lock()
        s.droppedCaptureFrames = droppedTotal
        statsLock.unlock()
    }

    func takeFrameCount() -> Int {
        statsLock.lock()
        defer { statsLock.unlock() }
        let n = framesSinceStats
        framesSinceStats = 0
        return n
    }

    func resetDropCounter() {
        statsLock.lock()
        droppedTotal = 0
        statsLock.unlock()
    }

    // MARK: Delegates

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            statsLock.lock()
            framesSinceStats += 1
            statsLock.unlock()
            onVideo?(pixelBuffer, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        } else if output === audioOutput {
            onAudio?(sampleBuffer)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output === videoOutput else { return }
        statsLock.lock()
        droppedTotal += 1
        statsLock.unlock()
    }

    // MARK: Interruptions (sessionQueue)

    private func handleInterruption(_ note: Notification) {
        var reason = "相机被系统暂停"
        if let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int,
           let r = AVCaptureSession.InterruptionReason(rawValue: raw) {
            switch r {
            case .videoDeviceNotAvailableInBackground: reason = "Z录相机 已切到后台"
            case .audioDeviceInUseByAnotherClient: reason = "麦克风被其他应用占用（如来电）"
            case .videoDeviceInUseByAnotherClient: reason = "相机被其他应用占用"
            case .videoDeviceNotAvailableWithMultipleForegroundApps: reason = "分屏/多任务时无法使用相机"
            case .videoDeviceNotAvailableDueToSystemPressure: reason = "iPhone 温度过高，系统暂停了相机"
            default: break
            }
        }
        interruption = reason
        onInterruption?(reason)
        onEvent?(DeviceEvent(kind: .interrupted, message: "iPhone 画面中断：\(reason)"))
    }

    private func handleInterruptionEnded() {
        guard interruption != nil else { return }
        interruption = nil
        onInterruption?(nil)
        onEvent?(DeviceEvent(kind: .resumed, message: "iPhone 画面已恢复"))
    }

    private func handleRuntimeError(_ note: Notification) {
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
        onEvent?(DeviceEvent(kind: .warning, message: "相机运行出错（\(error?.code.rawValue ?? -1)），正在自动重启"))
        guard wantRunning else { return }
        sessionQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.wantRunning, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    /// Re-starts the session after returning to the foreground if it stopped on its own.
    func resumeIfNeeded() {
        guard wantRunning, !session.isRunning else { return }
        session.startRunning()
    }

    // MARK: Helpers

    static func virtualZoomMultiplier(_ dev: AVCaptureDevice) -> Double {
        if #available(iOS 18.0, *) {
            return Double(dev.displayVideoZoomFactorMultiplier)
        }
        return dev.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera } ? 0.5 : 1.0
    }

    private func activeLensName(_ dev: AVCaptureDevice) -> String {
        let type = dev.isVirtualDevice ? (dev.activePrimaryConstituent?.deviceType ?? dev.deviceType) : dev.deviceType
        switch type {
        case .builtInUltraWideCamera: return "超广角（0.5×）"
        case .builtInTelephotoCamera: return "长焦（\(Fmt.zoom(inventory.teleBase))）"
        case .builtInWideAngleCamera: return "主摄（1×）"
        default: return dev.localizedName
        }
    }

    private func clampISO(_ dev: AVCaptureDevice, _ iso: Float) -> Float {
        min(max(iso, dev.activeFormat.minISO), dev.activeFormat.maxISO)
    }

    /// Converts a normalized point in the rotated output image into sensor coordinates (landscape, origin top-left).
    private func sensorPoint(fromOutput p: CGPoint) -> CGPoint {
        let x = min(max(p.x, 0), 1)
        let y = min(max(p.y, 0), 1)
        switch config?.rotation ?? .landscape {
        case .landscape: return CGPoint(x: x, y: y)
        case .portrait: return CGPoint(x: y, y: 1 - x)
        case .landscapeFlipped: return CGPoint(x: 1 - x, y: 1 - y)
        case .portraitFlipped: return CGPoint(x: 1 - y, y: x)
        }
    }
}
