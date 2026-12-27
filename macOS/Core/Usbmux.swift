import Darwin
import Foundation

/// Minimal client for macOS `usbmuxd`, which tunnels TCP connections to apps on USB-connected iOS devices.
enum Usbmux {
    static let socketPath = "/var/run/usbmuxd"

    enum UsbmuxError: Error, LocalizedError {
        case socket(String)
        case protocolError(String)
        case refused(Int)

        var errorDescription: String? {
            switch self {
            case .socket(let s): return "usbmuxd 连接失败：\(s)"
            case .protocolError(let s): return "usbmuxd 协议错误：\(s)"
            case .refused(let n):
                switch n {
                case 3: return "iPhone 上的 Z录相机 没有打开（或不在前台）"
                case 2: return "设备已断开"
                default: return "usbmuxd 拒绝连接（代码 \(n)）"
                }
            }
        }
    }

    // MARK: Socket helpers

    static func openSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UsbmuxError.socket(String(cString: strerror(errno))) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < capacity else {
            close(fd)
            throw UsbmuxError.socket("路径过长")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        guard result == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw UsbmuxError.socket(message)
        }
        return fd
    }

    static func setReceiveTimeout(_ fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard var ptr = raw.baseAddress else { return }
            var left = raw.count
            while left > 0 {
                let n = Darwin.send(fd, ptr, left, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw UsbmuxError.socket(String(cString: strerror(errno)))
                }
                left -= n
                ptr = ptr.advanced(by: n)
            }
        }
    }

    static func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
        var data = Data(count: count)
        var got = 0
        while got < count {
            let n = data.withUnsafeMutableBytes { raw in
                recv(fd, raw.baseAddress!.advanced(by: got), count - got, 0)
            }
            if n == 0 { throw UsbmuxError.socket("连接已关闭") }
            if n < 0 {
                if errno == EINTR { continue }
                throw UsbmuxError.socket(String(cString: strerror(errno)))
            }
            got += n
        }
        return data
    }

    static func sendPlist(_ fd: Int32, _ dict: [String: Any], tag: UInt32) throws {
        let body = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        var w = ByteWriter(capacity: 16 + body.count)
        w.u32(UInt32(16 + body.count))
        w.u32(1)   // version: plist
        w.u32(8)   // message: plist
        w.u32(tag)
        w.bytes(body)
        try writeAll(fd, w.data)
    }

    static func readPlist(_ fd: Int32) throws -> [String: Any] {
        var header = ByteReader(try readExactly(fd, 16))
        let length = Int(try header.u32())
        guard length >= 16, length < 4 * 1024 * 1024 else { throw UsbmuxError.protocolError("长度异常 \(length)") }
        let body = try readExactly(fd, length - 16)
        guard let dict = try PropertyListSerialization.propertyList(from: body, options: [], format: nil) as? [String: Any] else {
            throw UsbmuxError.protocolError("无法解析响应")
        }
        return dict
    }

    private static var baseRequest: [String: Any] {
        ["ClientVersionString": "zcam-1.0", "ProgName": "ZCam", "kLibUSBMuxVersion": 3]
    }

    /// Opens a raw TCP tunnel to `port` on the device. Returns a connected socket.
    static func connect(deviceID: Int, port: UInt16) throws -> Int32 {
        let fd = try openSocket()
        do {
            setReceiveTimeout(fd, seconds: 3)
            var request = baseRequest
            request["MessageType"] = "Connect"
            request["DeviceID"] = deviceID
            request["PortNumber"] = Int(port.bigEndian)   // usbmuxd expects network byte order
            try sendPlist(fd, request, tag: 1)
            let response = try readPlist(fd)
            let number = (response["Number"] as? Int) ?? -1
            guard number == 0 else { throw UsbmuxError.refused(number) }
            setReceiveTimeout(fd, seconds: 0)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func listenRequest() -> [String: Any] {
        var request = baseRequest
        request["MessageType"] = "Listen"
        return request
    }
}

/// Watches usbmuxd for USB-attached iOS devices on a background thread.
final class UsbmuxDeviceWatcher {
    struct Device: Hashable {
        let id: Int
        let serial: String
        let viaUSB: Bool
    }

    /// Callbacks are invoked on the watcher thread.
    var onAttach: ((Device) -> Void)?
    var onDetach: ((Int) -> Void)?
    var onReset: (() -> Void)?
    var onError: ((String) -> Void)?

    private let lock = NSLock()
    private var running = false
    private var fd: Int32 = -1

    func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        lock.unlock()
        let thread = Thread { [weak self] in self?.loop() }
        thread.name = "zcam.usbmux.watch"
        thread.qualityOfService = .utility
        thread.start()
    }

    func stop() {
        lock.lock()
        running = false
        let current = fd
        lock.unlock()
        if current >= 0 { shutdown(current, SHUT_RDWR) }
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func loop() {
        while isRunning {
            var socketFD: Int32 = -1
            do {
                socketFD = try Usbmux.openSocket()
                lock.lock(); fd = socketFD; lock.unlock()
                try Usbmux.sendPlist(socketFD, Usbmux.listenRequest(), tag: 1)
                let first = try Usbmux.readPlist(socketFD)
                guard (first["Number"] as? Int) == 0 else {
                    throw Usbmux.UsbmuxError.protocolError("Listen 被拒绝")
                }
                while isRunning {
                    let message = try Usbmux.readPlist(socketFD)
                    handle(message)
                }
            } catch {
                if isRunning { onError?(error.localizedDescription) }
            }
            if socketFD >= 0 { close(socketFD) }
            lock.lock(); fd = -1; lock.unlock()
            onReset?()
            if isRunning { Thread.sleep(forTimeInterval: 2) }
        }
    }

    private func handle(_ message: [String: Any]) {
        switch message["MessageType"] as? String {
        case "Attached":
            guard let id = message["DeviceID"] as? Int else { return }
            let props = message["Properties"] as? [String: Any] ?? [:]
            let type = props["ConnectionType"] as? String ?? "USB"
            let serial = props["SerialNumber"] as? String ?? "\(id)"
            onAttach?(Device(id: id, serial: serial, viaUSB: type == "USB"))
        case "Detached":
            if let id = message["DeviceID"] as? Int { onDetach?(id) }
        default:
            break
        }
    }
}
