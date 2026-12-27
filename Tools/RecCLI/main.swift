import CoreMedia
import Foundation

// zcamrec — headless test client for the Mac side (same core code as the app).
//   zcamrec verify <file.mov>...
//   zcamrec record --seconds 20 [--preset 4K30] [--rotation 0|90|180|270] [--bitrate 50]
//                  [--out DIR] [--no-audio] [--prefer usb|wifi|<device-id>] [--commands]

setvbuf(stdout, nil, _IONBF, 0)

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    print("[\(f.string(from: Date()))] \(s)")
}

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
    print("用法: zcamrec verify <file>... | zcamrec record --seconds N [...]")
    exit(2)
}
args.removeFirst()

func value(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

switch command {
case "verify":
    var allOK = true
    for path in args {
        let report = FileVerifier.verify(url: URL(fileURLWithPath: path))
        print("== \(path)\n\(report.summary)\n")
        allOK = allOK && report.ok
    }
    exit(allOK ? 0 : 1)

case "record":
    let seconds = Double(value("--seconds") ?? "10") ?? 10
    var config = CaptureConfig()
    if let p = value("--preset"), let preset = VideoPreset(rawValue: p) {
        config.preset = preset
        config.bitrateMbps = preset.defaultBitrateMbps
    }
    if let b = value("--bitrate"), let mbps = Double(b) { config.bitrateMbps = mbps }
    if let r = value("--rotation"), let deg = Int(r), let rot = OutputRotation(rawValue: deg) { config.rotation = rot }
    if args.contains("--no-audio") { config.audioEnabled = false }
    let out = URL(fileURLWithPath: value("--out") ?? (NSHomeDirectory() + "/Movies/Z录相机素材/测试"))
    let exerciseCommands = args.contains("--commands")
    let prefer = value("--prefer")

    let session = SessionController(saveFolder: out)
    var lastConnection = ""
    var recordingStarted = false
    var stopRequested = false
    var savedReports: [(URL, String, Bool)] = []
    var startDate: Date?
    var lastStatusPrint = Date.distantPast
    var maxQueue = 0
    var maxDropped = 0
    var lostFrames = 0
    var incompatibleAt: Date?

    session.onNotice = { notice in
        switch notice {
        case .info(let s): log("ℹ️ \(s)")
        case .warning(let s): log("⚠️ \(s)")
        case .error(let s): log("❌ \(s)")
        case .fileSaved(let url, let summary, let ok):
            log("💾 \(url.lastPathComponent)\n\(summary)")
            savedReports.append((url, summary, ok))
        }
    }

    session.onSnapshot = { snap in
        lostFrames = snap.transportLostFrames
        let c = "\(snap.connection)"
        if c != lastConnection {
            lastConnection = c
            log("连接状态: \(c)")
            if case .incompatible = snap.connection {
                if incompatibleAt == nil { incompatibleAt = Date() }
            } else {
                incompatibleAt = nil
            }
        }
        if let inc = incompatibleAt, Date().timeIntervalSince(inc) > 3 {
            log("协议不兼容状态保持稳定，退出")
            exit(4)
        }
        if let s = snap.status {
            maxQueue = max(maxQueue, s.queuedMs)
            maxDropped = max(maxDropped, s.droppedNetworkFrames + s.droppedCaptureFrames)
        }
        if Date().timeIntervalSince(lastStatusPrint) > 2, snap.receivingVideo {
            lastStatusPrint = Date()
            let s = snap.status
            log(String(format: "接收 %.0f fps · %.1f Mbps · %dx%d · 录制 %@ %.1fs %@ · iPhone 队列 %d ms 丢帧 %d 温度 %@",
                       snap.receiveFps, snap.receiveMbps, snap.videoWidth, snap.videoHeight,
                       "\(snap.recording.phase)", snap.recording.duration, Fmt.bytes(snap.recording.bytes),
                       s?.queuedMs ?? 0, (s?.droppedNetworkFrames ?? 0) + (s?.droppedCaptureFrames ?? 0), Fmt.thermal(s?.thermalState ?? 0)))
        }
        if !recordingStarted, snap.connection.isConnected, snap.receivingVideo {
            recordingStarted = true
            log("开始录制 \(seconds)s → \(out.path)")
            startDate = Date()
            session.startRecording()
            if exerciseCommands {
                let steps: [(Double, CameraCommand)] = [
                    (2, .setZoom(factor: 0.5, smooth: true)), (4, .setZoom(factor: 1, smooth: true)),
                    (6, .setFocusMode(mode: .locked)), (7, .focusAt(x: 0.5, y: 0.5)),
                    (8, .setExposureMode(mode: .antiFlicker50)), (10, .setExposureMode(mode: .continuous)),
                    (11, .setZoom(factor: 2, smooth: false)), (12, .setZoom(factor: 1, smooth: false)),
                ]
                for (t, cmd) in steps {
                    DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                        log("→ 指令 \(cmd)")
                        session.send(cmd)
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                stopRequested = true
                log("停止录制")
                session.stopRecording()
            }
        }
    }

    session.start(config: config, autoResume: true)
    if let prefer {
        if prefer == "usb" || prefer == "wifi" {
            // Pick the first device of that transport once discovered.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                session.queue.async {
                    if let entry = session.connections.devices.first(where: { $0.transport.rawValue.lowercased().hasPrefix(prefer == "usb" ? "usb" : "wi") }) {
                        session.selectDevice(entry.id)
                    }
                }
            }
        } else {
            session.selectDevice(prefer)
        }
    }

    // Exit once files were verified after stopping, or on timeout.
    let timeout = seconds + 60
    let t0 = Date()
    Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
        if stopRequested, let start = startDate, Date().timeIntervalSince(start) > seconds + 1.5, !savedReports.isEmpty {
            session.queue.async {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    let ok = savedReports.allSatisfy { $0.2 }
                    log("结束：传输丢失帧 \(lostFrames)；\(savedReports.count) 个文件，\(ok ? "全部通过" : "存在问题")；iPhone 最大队列 \(maxQueue) ms，最大丢帧计数 \(maxDropped)")
                    exit(ok ? 0 : 1)
                }
            }
            stopRequested = false
        }
        if Date().timeIntervalSince(t0) > timeout {
            log("超时退出（\(Int(timeout))s）")
            exit(3)
        }
    }
    RunLoop.main.run()

case "probe":
    let out = URL(fileURLWithPath: NSHomeDirectory() + "/Movies/Z录相机素材/真机测试")
    let session = SessionController(saveFolder: out)
    var started = false
    var latestStatus: DeviceStatus?
    session.onNotice = { notice in
        switch notice {
        case .info(let s): log("ℹ️ \(s)")
        case .warning(let s): log("⚠️ \(s)")
        case .error(let s): log("❌ \(s)")
        case .fileSaved: break
        }
    }
    session.onSnapshot = { snap in
        if let s = snap.status { latestStatus = s }
        if !started, snap.connection.isConnected, snap.receivingVideo, let s = snap.status {
            started = true
            log("初始状态: camera=\(s.cameraName) activeLens=\(s.activeLens) zoom=\(String(format: "%.2f", s.zoom)) range=[\(String(format: "%.2f", s.minZoom))..\(String(format: "%.2f", s.maxZoom))] stops=\(s.lensStops) autoMacro=\(s.autoMacro) focus=\(s.focusMode) lensPos=\(String(format: "%.2f", s.lensPosition)) exp=\(s.exposureMode) iso=\(Int(s.iso)) shutter=\(Fmt.shutter(s.exposureDuration)) ev=\(String(format: "%.1f", s.exposureBias)) wb=\(s.whiteBalanceMode) torchAvail=\(s.torchAvailable) bat=\(Int(s.batteryLevel * 100))% charging=\(s.charging)")
            let steps: [(Double, String, CameraCommand)] = [
                (1.0, "zoom 0.5x", .setZoom(factor: 0.5, smooth: false)),
                (2.5, "zoom 1.0x", .setZoom(factor: 1.0, smooth: false)),
                (4.0, "zoom 2.0x", .setZoom(factor: 2.0, smooth: false)),
                (5.5, "zoom 5.0x", .setZoom(factor: 5.0, smooth: false)),
                (7.0, "zoom 1.0x", .setZoom(factor: 1.0, smooth: false)),
                (8.5, "autoMacro=true", .setAutoMacro(enabled: true)),
                (9.5, "autoMacro=false", .setAutoMacro(enabled: false)),
                (10.5, "manual focus 0.5", .setLensPosition(position: 0.5)),
                (12.0, "focus continuous", .setFocusMode(mode: .continuous)),
                (13.0, "exposure locked", .setExposureMode(mode: .locked)),
                (14.5, "exposure antiFlicker50", .setExposureMode(mode: .antiFlicker50)),
                (16.0, "exposure bias +0.7", .setExposureBias(ev: 0.7)),
                (17.5, "exposure continuous", .setExposureMode(mode: .continuous)),
                (18.5, "wb locked", .setWhiteBalance(mode: .locked)),
                (19.5, "wb continuous", .setWhiteBalance(mode: .continuous)),
                (20.5, "torch 0.15", .setTorch(level: 0.15)),
                (22.0, "torch 0", .setTorch(level: 0)),
            ]
            for (t, label, cmd) in steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    log("→ [\(label)] \(cmd)")
                    session.send(cmd)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + t + 0.9) {
                    if let cur = latestStatus {
                        log("  ← 状态: lens=\(cur.activeLens) zoom=\(String(format: "%.2f", cur.zoom)) focus=\(cur.focusMode)(\(String(format: "%.2f", cur.lensPosition))) exp=\(cur.exposureMode) iso=\(Int(cur.iso)) shutter=\(Fmt.shutter(cur.exposureDuration)) ev=\(String(format: "%.1f", cur.exposureBias)) wb=\(cur.whiteBalanceMode) torch=\(String(format: "%.2f", cur.torchLevel))")
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 24.0) {
                log("probe 完成")
                exit(0)
            }
        }
    }
    session.start(config: CaptureConfig(), autoResume: false)
    DispatchQueue.main.asyncAfter(deadline: .now() + 35) {
        log("probe 超时")
        exit(3)
    }
    RunLoop.main.run()

default:
    print("未知命令 \(command)")
    exit(2)
}
