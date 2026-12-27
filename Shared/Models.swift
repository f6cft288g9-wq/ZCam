import Foundation

// MARK: - Capture configuration

enum VideoPreset: String, Codable, CaseIterable, Identifiable {
    case uhd30 = "4K30"
    case uhd60 = "4K60"
    case fhd60 = "1080p60"
    case fhd30 = "1080p30"

    var id: String { rawValue }

    /// Sensor-native (landscape) dimensions.
    var width: Int { isUHD ? 3840 : 1920 }
    var height: Int { isUHD ? 2160 : 1080 }
    var fps: Int { (self == .uhd60 || self == .fhd60) ? 60 : 30 }
    var isUHD: Bool { self == .uhd30 || self == .uhd60 }

    var defaultBitrateMbps: Double {
        switch self {
        case .uhd30: return 50
        case .uhd60: return 80
        case .fhd60: return 25
        case .fhd30: return 16
        }
    }

    var bitrateRange: ClosedRange<Double> {
        isUHD ? 20...100 : 8...40
    }

    var label: String {
        switch self {
        case .uhd30: return "4K · 30fps"
        case .uhd60: return "4K · 60fps"
        case .fhd60: return "1080p · 60fps"
        case .fhd30: return "1080p · 30fps"
        }
    }
}

/// Clockwise rotation applied to the sensor image (sensor native = landscape).
enum OutputRotation: Int, Codable, CaseIterable, Identifiable {
    case landscape = 0
    case portrait = 90
    case landscapeFlipped = 180
    case portraitFlipped = 270

    var id: Int { rawValue }
    var isPortrait: Bool { self == .portrait || self == .portraitFlipped }

    var label: String {
        switch self {
        case .landscape: return "横版"
        case .portrait: return "竖版"
        case .landscapeFlipped: return "横版·倒转"
        case .portraitFlipped: return "竖版·倒转"
        }
    }
}

struct CaptureConfig: Codable, Equatable {
    var preset: VideoPreset = .uhd30
    var bitrateMbps: Double = VideoPreset.uhd30.defaultBitrateMbps
    var rotation: OutputRotation = .landscape
    var audioEnabled: Bool = true
    var stabilization: Bool = false

    /// Output dimensions after rotation.
    var outputWidth: Int { rotation.isPortrait ? preset.height : preset.width }
    var outputHeight: Int { rotation.isPortrait ? preset.width : preset.height }

    /// True when changing from `self` to `other` requires restarting capture (not just a live tweak).
    func requiresRestart(comparedTo other: CaptureConfig) -> Bool {
        preset != other.preset || rotation != other.rotation || audioEnabled != other.audioEnabled || stabilization != other.stabilization
    }
}

enum FocusMode: String, Codable {
    case continuous
    case locked
}

enum ExposureMode: String, Codable {
    case continuous
    case locked
    /// Shutter fixed to a multiple of 1/100 s to avoid banding under 50 Hz mains lighting.
    case antiFlicker50
}

enum WhiteBalanceMode: String, Codable {
    case continuous
    case locked
}

// MARK: - Commands (Mac -> iPhone)

enum CameraCommand: Codable {
    case startStream(config: CaptureConfig)
    case stopStream
    case updateBitrate(mbps: Double)
    case forceKeyframe
    /// Display zoom factor as shown in the Camera app (0.5 = ultra wide, 1 = main, 5 = tele).
    case setZoom(factor: Double, smooth: Bool)
    case setAutoMacro(enabled: Bool)
    /// Normalized point in the *output* image (0...1, origin top-left).
    case focusAt(x: Double, y: Double)
    case setFocusMode(mode: FocusMode)
    case setLensPosition(position: Float)
    case setExposureMode(mode: ExposureMode)
    case setExposureBias(ev: Float)
    case setWhiteBalance(mode: WhiteBalanceMode)
    case setTorch(level: Float)
    case setRecordingIndicator(recording: Bool)
}

struct CommandEnvelope: Codable {
    let id: UInt32
    let command: CameraCommand
}

struct AckPayload: Codable {
    let id: UInt32
    let ok: Bool
    let message: String?
}

struct HelloPayload: Codable {
    let protocolVersion: Int
    let appVersion: String
    let role: String          // "phone" / "mac" / "mock"
    let deviceName: String
    let deviceModel: String
    let osVersion: String
}

struct DeviceEvent: Codable {
    enum Kind: String, Codable {
        case info
        case warning
        case error
        case interrupted
        case resumed
    }

    let kind: Kind
    let message: String
}

// MARK: - Status (iPhone -> Mac, ~2 Hz)

struct DeviceStatus: Codable, Equatable {
    // Device
    var batteryLevel: Float = -1
    var charging: Bool = false
    var thermalState: Int = 0          // 0 nominal, 1 fair, 2 serious, 3 critical
    var lowPowerMode: Bool = false

    // Stream
    var streaming: Bool = false
    var interruption: String? = nil
    var config: CaptureConfig? = nil
    var measuredFps: Double = 0
    var encodedMbps: Double = 0
    var droppedCaptureFrames: Int = 0
    var droppedNetworkFrames: Int = 0
    var queuedMs: Int = 0

    // Lens / zoom
    var cameraName: String = ""
    var zoom: Double = 1
    var minZoom: Double = 1
    var maxZoom: Double = 1
    var lensStops: [Double] = [1]
    var activeLens: String = ""
    var autoMacro: Bool = false

    // Focus / exposure / white balance
    var focusMode: FocusMode = .continuous
    var lensPosition: Float = 0.5
    var exposureMode: ExposureMode = .continuous
    var iso: Float = 0
    var exposureDuration: Double = 0
    var exposureBias: Float = 0
    var minExposureBias: Float = -3
    var maxExposureBias: Float = 3
    var whiteBalanceMode: WhiteBalanceMode = .continuous
    var torchAvailable: Bool = false
    var torchLevel: Float = 0
}

// MARK: - Helpers

enum DeviceNames {
    private static let table: [String: String] = [
        "iPhone17,1": "iPhone 16 Pro",
        "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16",
        "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e",
        "iPhone16,1": "iPhone 15 Pro",
        "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone15,4": "iPhone 15",
        "iPhone15,5": "iPhone 15 Plus",
        "iPhone18,1": "iPhone 17 Pro",
        "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17",
        "iPad14,8": "iPad Air 11 (M2)",
        "iPad14,9": "iPad Air 11 (M2)",
        "iPad14,10": "iPad Air 13 (M2)",
        "iPad14,11": "iPad Air 13 (M2)",
    ]

    static func friendly(_ model: String) -> String {
        table[model] ?? model
    }

    static func machineIdentifier() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}

enum Fmt {
    static func shutter(_ seconds: Double) -> String {
        guard seconds > 0 else { return "—" }
        if seconds >= 0.5 { return String(format: "%.1fs", seconds) }
        return "1/\(Int((1.0 / seconds).rounded()))"
    }

    static func zoom(_ z: Double) -> String {
        if abs(z - z.rounded()) < 0.05 { return "\(Int(z.rounded()))×" }
        return String(format: "%.1f×", z)
    }

    static func duration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }

    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useMB, .useGB]
        return f.string(fromByteCount: n)
    }

    static func thermal(_ state: Int) -> String {
        switch state {
        case 0: return "正常"
        case 1: return "略热"
        case 2: return "偏热"
        default: return "过热"
        }
    }
}
