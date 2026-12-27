import Foundation

protocol PhoneLinkDelegate: AnyObject {
    func linkDidReceiveHello(_ link: PhoneLink, hello: HelloPayload)
    func link(_ link: PhoneLink, didReceiveFormat format: VideoFormatPayload)
    func link(_ link: PhoneLink, didReceiveVideo frame: VideoFramePayload, isKey: Bool)
    func link(_ link: PhoneLink, didReceiveAudio frame: AudioFramePayload)
    func link(_ link: PhoneLink, didReceiveStatus status: DeviceStatus)
    func link(_ link: PhoneLink, didReceiveAck ack: AckPayload)
    func link(_ link: PhoneLink, didReceiveEvent event: DeviceEvent)
    func linkDidClose(_ link: PhoneLink, reason: String)
}

/// Session with one capture device: framing, handshake, heartbeat and command ids.
/// All delegate callbacks are delivered on `deliveryQueue`, in arrival order.
final class PhoneLink {
    let transport: Transport
    let identifier: String
    let deliveryQueue: DispatchQueue
    weak var delegate: PhoneLinkDelegate?

    private let stream: ByteStream
    private let decoder = WireDecoder()
    private var heartbeatTimer: DispatchSourceTimer?
    private var lastReceive = Date()
    private var closed = false
    private let idLock = NSLock()
    private var nextCommandID: UInt32 = 1
    private(set) var hello: HelloPayload?

    /// Media bytes received (for bitrate display), delivery-queue confined.
    private(set) var receivedBytes: Int64 = 0

    init(stream: ByteStream, transport: Transport, identifier: String, deliveryQueue: DispatchQueue) {
        self.stream = stream
        self.transport = transport
        self.identifier = identifier
        self.deliveryQueue = deliveryQueue
    }

    func start() {
        stream.onData = { [weak self] data in
            guard let self else { return }
            // Decoding happens on the stream's own thread; delivery is serialized on deliveryQueue.
            let messages: [WireMessage]
            do {
                messages = try self.decoder.append(data)
            } catch {
                self.stream.close(reason: error.localizedDescription)
                return
            }
            guard !messages.isEmpty else { return }
            self.deliveryQueue.async { self.handle(messages, bytes: data.count) }
        }
        stream.onClose = { [weak self] reason in
            guard let self else { return }
            self.deliveryQueue.async { self.finish(reason) }
        }
        stream.start()

        let hello = HelloPayload(
            protocolVersion: ZCamConst.protocolVersion,
            appVersion: ZCamConst.appVersion,
            role: "mac",
            deviceName: Host.current().localizedName ?? "Mac",
            deviceModel: DeviceNames.machineIdentifier(),
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
        stream.send(WireCodec.encode(.hello, payload: JSONIO.encode(hello)))

        deliveryQueue.async { self.startHeartbeat() }
    }

    @discardableResult
    func send(_ command: CameraCommand) -> UInt32 {
        idLock.lock()
        let id = nextCommandID
        nextCommandID &+= 1
        idLock.unlock()
        stream.send(WireCodec.encode(.command, payload: JSONIO.encode(CommandEnvelope(id: id, command: command))))
        return id
    }

    func close(reason: String) {
        stream.close(reason: reason)
    }

    // MARK: Private (deliveryQueue)

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: deliveryQueue)
        timer.schedule(deadline: .now() + ZCamConst.heartbeatInterval, repeating: ZCamConst.heartbeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            self.stream.send(WireCodec.encode(.heartbeat))
            if Date().timeIntervalSince(self.lastReceive) > ZCamConst.heartbeatTimeout {
                self.stream.close(reason: "超过 \(Int(ZCamConst.heartbeatTimeout)) 秒没有收到 iPhone 数据")
            }
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func handle(_ messages: [WireMessage], bytes: Int) {
        guard !closed else { return }
        lastReceive = Date()
        receivedBytes += Int64(bytes)
        for message in messages {
            do {
                switch message.type {
                case .hello:
                    let h = try JSONIO.decode(HelloPayload.self, from: message.payload)
                    hello = h
                    delegate?.linkDidReceiveHello(self, hello: h)
                case .videoFormat:
                    delegate?.link(self, didReceiveFormat: try VideoFormatPayload.decode(message.payload))
                case .videoFrame:
                    let frame = try VideoFramePayload.decode(message.payload)
                    delegate?.link(self, didReceiveVideo: frame, isKey: message.flags & WireFlags.keyframe != 0)
                case .audioFrame:
                    delegate?.link(self, didReceiveAudio: try AudioFramePayload.decode(message.payload))
                case .status:
                    delegate?.link(self, didReceiveStatus: try JSONIO.decode(DeviceStatus.self, from: message.payload))
                case .ack:
                    delegate?.link(self, didReceiveAck: try JSONIO.decode(AckPayload.self, from: message.payload))
                case .event:
                    delegate?.link(self, didReceiveEvent: try JSONIO.decode(DeviceEvent.self, from: message.payload))
                case .heartbeat, .command:
                    break
                }
            } catch {
                // A single malformed message is skipped rather than killing the session.
                continue
            }
        }
    }

    private func finish(_ reason: String) {
        guard !closed else { return }
        closed = true
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        delegate?.linkDidClose(self, reason: reason)
    }
}
