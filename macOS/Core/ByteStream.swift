import Darwin
import Foundation
import Network

enum Transport: String {
    case usb = "USB"
    case wifi = "Wi-Fi"

    var label: String { self == .usb ? "USB 有线" : "Wi-Fi" }
}

/// A bidirectional byte stream. Callbacks are delivered in order on a single background thread/queue.
protocol ByteStream: AnyObject {
    var onData: ((Data) -> Void)? { get set }
    var onClose: ((String) -> Void)? { get set }
    func start()
    func send(_ data: Data)
    func close(reason: String)
}

/// Stream over a connected POSIX socket (used for the usbmuxd tunnel).
final class SocketStream: ByteStream {
    var onData: ((Data) -> Void)?
    var onClose: ((String) -> Void)?

    private let fd: Int32
    private let writeQueue = DispatchQueue(label: "zcam.socket.write", qos: .userInteractive)
    private let lock = NSLock()
    private var closed = false
    private var closeReason = "连接已关闭"

    init(fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var size: Int32 = 4 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    func start() {
        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "zcam.socket.read"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func readLoop() {
        let capacity = 512 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        var reason = "iPhone 已断开"
        while true {
            let n = recv(fd, buffer, capacity, 0)
            if n > 0 {
                onData?(Data(bytes: buffer, count: n))
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                reason = "读取失败：\(String(cString: strerror(errno)))"
                break
            }
        }
        lock.lock()
        let alreadyClosed = closed
        closed = true
        if alreadyClosed { reason = closeReason }
        lock.unlock()
        // Close the descriptor on the write queue so no write can hit a recycled fd.
        writeQueue.async { [fd] in Darwin.close(fd) }
        onClose?(reason)
    }

    func send(_ data: Data) {
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let isClosed = self.closed
            self.lock.unlock()
            guard !isClosed else { return }
            do {
                try Usbmux.writeAll(self.fd, data)
            } catch {
                self.close(reason: "发送失败：\(error.localizedDescription)")
            }
        }
    }

    func close(reason: String) {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        closeReason = reason
        lock.unlock()
        // Unblocks recv() in the read loop, which then finishes the shutdown.
        shutdown(fd, SHUT_RDWR)
    }
}

/// Stream over Network.framework (used for Wi-Fi / Bonjour connections).
final class NWStream: ByteStream {
    var onData: ((Data) -> Void)?
    var onClose: ((String) -> Void)?
    /// Called once the connection is ready (on the stream's queue).
    var onReady: (() -> Void)?

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "zcam.nwstream", qos: .userInteractive)
    private var finished = false

    init(endpoint: NWEndpoint) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.connectionTimeout = 5
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = false
        connection = NWConnection(to: endpoint, using: params)
    }

    func open() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onReady?()
            case .failed(let error):
                self.finish("Wi-Fi 连接失败：\(error.localizedDescription)")
            case .waiting(let error):
                self.finish("Wi-Fi 连接不可用：\(error.localizedDescription)")
            case .cancelled:
                self.finish("连接已关闭")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Starts delivering data. Call after `onReady` and after `onData`/`onClose` are set.
    func start() {
        queue.async { self.receive() }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty { self.onData?(data) }
            if isComplete { self.finish("iPhone 已断开"); return }
            if let error { self.finish("接收错误：\(error.localizedDescription)"); return }
            self.receive()
        }
    }

    func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func close(reason: String) {
        queue.async { self.finish(reason) }
    }

    private func finish(_ reason: String) {
        guard !finished else { return }
        finished = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose?(reason)
    }
}
