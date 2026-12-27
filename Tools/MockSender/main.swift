import CoreMedia
import CoreVideo
import Foundation

// zcammock — pretends to be the iPhone app: synthetic 4K HEVC + a beep every second, served via Bonjour.
//   zcammock [--name ZCam-Mock] [--drop-after 8] [--pause-at 6 --pause-for 4] [--protocol 1]

setvbuf(stdout, nil, _IONBF, 0)
let args = CommandLine.arguments
func value(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let serviceName = value("--name") ?? "ZCam-Mock"
let dropAfter = value("--drop-after").flatMap(Double.init)          // disconnect client after N seconds of streaming
let pauseAt = value("--pause-at").flatMap(Double.init)              // stop sending frames at N seconds…
let pauseFor = value("--pause-for").flatMap(Double.init) ?? 4       // …for this long
let protocolOverride = value("--protocol").flatMap(Int.init)

func log(_ s: String) { print("[mock] \(s)") }

final class Mock: StreamServerDelegate {
    let server: StreamServer
    let encoder = HEVCEncoder()
    let work = DispatchQueue(label: "mock.work", qos: .userInteractive)
    var config = CaptureConfig()
    var timer: DispatchSourceTimer?
    var audioTimer: DispatchSourceTimer?
    var pool: CVPixelBufferPool?
    var poolSize = (0, 0)
    var frameNo = 0
    var streaming = false
    var streamStart = Date()
    var lastFormat: VideoFormatPayload?
    var statusTimer: DispatchSourceTimer?
    var zoom = 1.0
    var audioPTS: Int64 = 0
    var dropped = false
    var noise: [UInt8] = []

    init() {
        server = StreamServer(serviceName: serviceName, advertise: true)
        server.delegate = self
        server.onNeedKeyframe = { [weak self] in self?.encoder.requestKeyframe() }
        encoder.onFrame = { [weak self] frame in
            guard let self else { return }
            if let format = frame.format, format != self.lastFormat || frame.isKey {
                self.lastFormat = format
                self.server.sendVideoFormat(format)
            }
            self.server.sendVideoFrame(VideoFramePayload(ptsNanos: frame.ptsNanos, frameIndex: frame.index, data: frame.data), isKey: frame.isKey)
        }
        encoder.onError = { log("编码错误 \($0)") }
    }

    func start() { server.start() }

    // MARK: StreamServerDelegate (server queue)

    func serverListenerStateChanged(_ server: StreamServer, listening: Bool, detail: String) { log(detail) }

    func serverClientConnected(_ server: StreamServer, viaUSB: Bool) {
        log("Mac 已连接（\(viaUSB ? "loopback" : "网络")）")
        let hello = HelloPayload(protocolVersion: protocolOverride ?? ZCamConst.protocolVersion, appVersion: "mock", role: "mock",
                                 deviceName: serviceName, deviceModel: "iPhone17,1", osVersion: "mock")
        server.sendControl(.hello, payload: JSONIO.encode(hello))
        work.async { self.startStatus() }
    }

    func serverClientDisconnected(_ server: StreamServer, reason: String) {
        log("Mac 断开：\(reason)")
        work.async { self.stopStream() }
    }

    func server(_ server: StreamServer, didReceive message: WireMessage) {
        guard message.type == .command, let env = try? JSONIO.decode(CommandEnvelope.self, from: message.payload) else { return }
        work.async {
            var ok = true
            var note: String?
            switch env.command {
            case .startStream(let cfg):
                self.config = cfg
                self.startStream()
            case .stopStream:
                self.stopStream()
            case .updateBitrate(let mbps):
                self.config.bitrateMbps = mbps
                self.encoder.configure(bitrateMbps: mbps, fps: self.config.preset.fps)
            case .forceKeyframe:
                self.encoder.requestKeyframe()
            case .setZoom(let f, _):
                self.zoom = f
            case .focusAt, .setFocusMode, .setLensPosition, .setExposureMode, .setExposureBias, .setWhiteBalance, .setAutoMacro, .setRecordingIndicator:
                break
            case .setTorch:
                ok = false
                note = "模拟设备没有补光灯"
            }
            log("指令 #\(env.id): \(env.command)")
            server.sendControl(.ack, payload: JSONIO.encode(AckPayload(id: env.id, ok: ok, message: note)))
        }
    }

    // MARK: Streaming (work queue)

    func startStream() {
        stopStream()
        encoder.reset()
        encoder.configure(bitrateMbps: config.bitrateMbps, fps: config.preset.fps)
        let w = config.outputWidth, h = config.outputHeight
        if poolSize != (w, h) {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolSize = (w, h)
        }
        streaming = true
        streamStart = Date()
        frameNo = 0
        dropped = false
        audioPTS = Self.nowNanos()
        log("开始推流 \(config.preset.rawValue) \(w)x\(h) \(config.bitrateMbps) Mbps")

        let t = DispatchSource.makeTimerSource(flags: .strict, queue: work)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(config.preset.fps), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.produceFrame() }
        timer = t
        t.resume()

        if config.audioEnabled {
            let a = DispatchSource.makeTimerSource(flags: .strict, queue: work)
            a.schedule(deadline: .now(), repeating: 1024.0 / 48000.0, leeway: .milliseconds(1))
            a.setEventHandler { [weak self] in self?.produceAudio() }
            audioTimer = a
            a.resume()
        }
    }

    func stopStream() {
        timer?.cancel(); timer = nil
        audioTimer?.cancel(); audioTimer = nil
        streaming = false
    }

    func startStatus() {
        statusTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let snap = self.server.snapshot()
            var s = DeviceStatus()
            s.batteryLevel = 0.9
            s.charging = true
            s.streaming = self.streaming
            s.config = self.config
            s.measuredFps = Double(self.config.preset.fps)
            s.queuedMs = snap.queuedMilliseconds(bitrateMbps: self.config.bitrateMbps)
            s.droppedNetworkFrames = snap.droppedVideoFrames
            s.cameraName = "Mock Camera"
            s.zoom = self.zoom
            s.minZoom = 0.5
            s.maxZoom = 15
            s.lensStops = [0.5, 1, 2, 5]
            s.activeLens = self.zoom < 1 ? "超广角" : (self.zoom >= 5 ? "长焦" : "主摄")
            s.iso = 200
            s.exposureDuration = 1.0 / 60
            self.server.sendControl(.status, payload: JSONIO.encode(s))
        }
        statusTimer = t
        t.resume()
    }

    static func nowNanos() -> Int64 {
        CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .roundHalfAwayFromZero).value
    }

    func produceFrame() {
        guard streaming, let pool else { return }
        let elapsed = Date().timeIntervalSince(streamStart)
        if let dropAfter, elapsed > dropAfter, !dropped {
            dropped = true
            log("模拟断线")
            server.disconnectClient(reason: "模拟断线")
            return
        }
        if let pauseAt, elapsed > pauseAt, elapsed < pauseAt + pauseFor { return }

        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let pb else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let fps = config.preset.fps
        let barX = (frameNo % fps) * w / fps          // a bar sweeping once per second
        if noise.count < w * h + w * 4 {
            noise = (0..<(w * h + w * 4)).map { _ in UInt8.random(in: 16...235) }
        }
        let shift = (frameNo * 7919) % (w * 3)
        noise.withUnsafeBufferPointer { src in
            for row in 0..<h {
                let base = y + row * yStride
                // High-entropy content so the encoder runs at the real target bitrate.
                memcpy(base, src.baseAddress! + row * w + shift, w)
                let x0 = max(0, barX), x1 = min(w, barX + w / 40)
                if x1 > x0 { memset(base + x0, 235, x1 - x0) }
            }
        }
        let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * CVPixelBufferGetHeightOfPlane(pb, 1))
        CVPixelBufferUnlockBaseAddress(pb, [])
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)

        let pts = CMTime(value: Self.nowNanos(), timescale: 1_000_000_000)
        encoder.encode(pb, pts: pts)
        frameNo += 1
    }

    func produceAudio() {
        guard streaming else { return }
        let elapsed = Date().timeIntervalSince(streamStart)
        if let pauseAt, elapsed > pauseAt, elapsed < pauseAt + pauseFor { audioPTS += Int64(1024) * 1_000_000_000 / 48000; return }
        let frames = 1024
        var pcm = Data(count: frames * 2)
        let startSample = Int((audioPTS - 0) / (1_000_000_000 / 48000))
        pcm.withUnsafeMutableBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            for i in 0..<frames {
                let n = startSample + i
                let inBeep = (n % 48000) < 2400   // 50 ms beep each second
                let v = inBeep ? sin(Double(n) * 2 * .pi * 1000 / 48000) * 12000 : 0
                s[i] = Int16(v).littleEndian
            }
        }
        server.sendAudioFrame(AudioFramePayload(ptsNanos: audioPTS, sampleRate: 48000, channels: 1, frameCount: UInt32(frames), pcm: pcm))
        audioPTS += Int64(frames) * 1_000_000_000 / 48000
    }
}

let mock = Mock()
mock.start()
log("模拟 iPhone 已启动：Bonjour 名称 \(serviceName)，端口 \(ZCamConst.port)")
RunLoop.main.run()
