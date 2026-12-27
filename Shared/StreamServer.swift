import Foundation
import Network

protocol StreamServerDelegate: AnyObject {
    func serverClientConnected(_ server: StreamServer, viaUSB: Bool)
    func serverClientDisconnected(_ server: StreamServer, reason: String)
    func server(_ server: StreamServer, didReceive message: WireMessage)
    func serverListenerStateChanged(_ server: StreamServer, listening: Bool, detail: String)
}

/// Single-client TCP server used on the capture side (iPhone app / mock sender).
/// USB connections arrive through usbmuxd as loopback connections; Wi-Fi connections via Bonjour.
/// All internal state is confined to `queue`.
final class StreamServer {
    let queue = DispatchQueue(label: "zcam.server", qos: .userInteractive)
    weak var delegate: StreamServerDelegate?

    private let serviceName: String
    private let advertise: Bool
    private var listener: NWListener?
    private var connection: NWConnection?
    private var decoder = WireDecoder()
    private var restartWork: DispatchWorkItem?

    // Backpressure (queue confined)
    private var pendingBytes = 0
    private var dropUntilKeyframe = false
    private(set) var droppedVideoFrames = 0
    /// Above this many queued bytes, non-key video frames are dropped until the next keyframe.
    var videoHighWaterBytes = 8 * 1024 * 1024
    /// Above this, everything except control messages is dropped.
    var hardLimitBytes = 48 * 1024 * 1024
    /// Called (on `queue`) when the stream recovered from drops and needs a fresh keyframe.
    var onNeedKeyframe: (() -> Void)?

    private(set) var isClientConnected = false
    private(set) var clientViaUSB = false

    init(serviceName: String, advertise: Bool = true) {
        self.serviceName = serviceName
        self.advertise = advertise
    }

    func start() {
        queue.async { self.startListener() }
    }

    func stop() {
        queue.async {
            self.restartWork?.cancel()
            self.listener?.cancel()
            self.listener = nil
            self.dropConnection(reason: "服务已停止")
        }
    }

    struct Snapshot {
        let pendingBytes: Int
        let droppedVideoFrames: Int
        let connected: Bool
        let viaUSB: Bool

        func queuedMilliseconds(bitrateMbps: Double) -> Int {
            guard bitrateMbps > 0 else { return 0 }
            return Int(Double(pendingBytes * 8) / (bitrateMbps * 1_000_000) * 1000)
        }
    }

    /// Thread-safe snapshot. Must not be called from `queue` itself.
    func snapshot() -> Snapshot {
        queue.sync {
            Snapshot(pendingBytes: pendingBytes, droppedVideoFrames: droppedVideoFrames, connected: isClientConnected, viaUSB: clientViaUSB)
        }
    }

    func resetDropCounter() {
        queue.async { self.droppedVideoFrames = 0 }
    }

    // MARK: Sending (thread-safe)

    func sendControl(_ type: MsgType, payload: Data = Data()) {
        let packet = WireCodec.encode(type, payload: payload)
        queue.async { self.write(packet) }
    }

    func sendVideoFormat(_ format: VideoFormatPayload) {
        let packet = WireCodec.encode(.videoFormat, payload: format.encoded())
        queue.async {
            guard self.pendingBytes < self.hardLimitBytes else { return }
            self.write(packet)
        }
    }

    func sendVideoFrame(_ frame: VideoFramePayload, isKey: Bool) {
        let packet = WireCodec.encode(.videoFrame, flags: isKey ? WireFlags.keyframe : 0, payload: frame.encoded())
        queue.async {
            guard self.connection != nil else { return }
            if self.dropUntilKeyframe && !isKey {
                self.droppedVideoFrames += 1
                return
            }
            if isKey {
                if self.pendingBytes > self.hardLimitBytes {
                    self.droppedVideoFrames += 1
                    self.dropUntilKeyframe = true
                    return
                }
                self.dropUntilKeyframe = false
            } else if self.pendingBytes > self.videoHighWaterBytes {
                self.droppedVideoFrames += 1
                self.dropUntilKeyframe = true
                return
            }
            self.write(packet)
        }
    }

    func sendAudioFrame(_ frame: AudioFramePayload) {
        let packet = WireCodec.encode(.audioFrame, payload: frame.encoded())
        queue.async {
            guard self.connection != nil, self.pendingBytes < self.hardLimitBytes else { return }
            self.write(packet)
        }
    }

    func disconnectClient(reason: String) {
        queue.async { self.dropConnection(reason: reason) }
    }

    // MARK: Listener

    private func startListener() {
        restartWork?.cancel()
        listener?.cancel()

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = false

        guard let port = NWEndpoint.Port(rawValue: ZCamConst.port) else { return }
        let newListener: NWListener
        do {
            newListener = try NWListener(using: params, on: port)
        } catch {
            delegate?.serverListenerStateChanged(self, listening: false, detail: "端口 \(ZCamConst.port) 打开失败：\(error.localizedDescription)，2 秒后重试")
            scheduleRestart()
            return
        }
        if advertise {
            newListener.service = NWListener.Service(name: serviceName, type: ZCamConst.bonjourType)
        }
        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let self, let newListener, newListener === self.listener else { return }
            switch state {
            case .ready:
                self.delegate?.serverListenerStateChanged(self, listening: true, detail: "等待 Mac 连接")
            case .failed(let error):
                self.delegate?.serverListenerStateChanged(self, listening: false, detail: "监听失败：\(error.localizedDescription)，正在重试")
                newListener.cancel()
                self.listener = nil
                self.scheduleRestart()
            case .waiting(let error):
                self.delegate?.serverListenerStateChanged(self, listening: false, detail: "等待网络：\(error.localizedDescription)")
            default:
                break
            }
        }
        newListener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        listener = newListener
        newListener.start(queue: queue)
    }

    private func scheduleRestart() {
        let work = DispatchWorkItem { [weak self] in self?.startListener() }
        restartWork = work
        queue.asyncAfter(deadline: .now() + 2, execute: work)
    }

    // MARK: Connection

    private func accept(_ conn: NWConnection) {
        // A new client replaces the old one (e.g. the Mac reconnected before the old socket timed out).
        if connection != nil {
            dropConnection(reason: "新的连接已接入")
        }
        connection = conn
        decoder = WireDecoder()
        pendingBytes = 0
        dropUntilKeyframe = false
        droppedVideoFrames = 0

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, conn === self.connection else { return }
            switch state {
            case .ready:
                self.isClientConnected = true
                self.clientViaUSB = Self.isLoopback(conn.endpoint)
                self.delegate?.serverClientConnected(self, viaUSB: self.clientViaUSB)
                self.receive(on: conn)
            case .failed(let error):
                self.dropConnection(reason: "连接中断：\(error.localizedDescription)")
            case .cancelled:
                self.dropConnection(reason: "连接已关闭")
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn, conn === self.connection else { return }
            if let data, !data.isEmpty {
                do {
                    for message in try self.decoder.append(data) {
                        self.delegate?.server(self, didReceive: message)
                    }
                } catch {
                    self.dropConnection(reason: error.localizedDescription)
                    return
                }
            }
            if isComplete {
                self.dropConnection(reason: "Mac 已断开")
                return
            }
            if let error {
                self.dropConnection(reason: "接收错误：\(error.localizedDescription)")
                return
            }
            self.receive(on: conn)
        }
    }

    private func write(_ packet: Data) {
        guard let conn = connection else { return }
        let size = packet.count
        pendingBytes += size
        conn.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            // Completion runs on `queue`.
            self.pendingBytes = max(0, self.pendingBytes - size)
            if error != nil { return }
            if self.dropUntilKeyframe && self.pendingBytes < self.videoHighWaterBytes / 4 {
                self.onNeedKeyframe?()
            }
        })
    }

    private func dropConnection(reason: String) {
        guard let conn = connection else { return }
        connection = nil
        conn.stateUpdateHandler = nil
        conn.cancel()
        pendingBytes = 0
        let wasConnected = isClientConnected
        isClientConnected = false
        if wasConnected {
            delegate?.serverClientDisconnected(self, reason: reason)
        }
    }

    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        if case let .hostPort(host, _) = endpoint {
            switch host {
            case .ipv4(let addr): return addr.isLoopback
            case .ipv6(let addr):
                if addr.isLoopback { return true }
                // IPv4-mapped loopback (::ffff:127.0.0.1)
                return addr.asIPv4?.isLoopback ?? false
            case .name(let name, _): return name == "localhost" || name.hasPrefix("127.")
            @unknown default: return false
            }
        }
        return false
    }
}
