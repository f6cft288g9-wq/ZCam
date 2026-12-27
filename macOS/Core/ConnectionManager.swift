import Foundation
import Network

struct DeviceEntry: Identifiable, Equatable {
    enum Target: Equatable {
        case usb(deviceID: Int)
        case wifi(NWEndpoint)
    }

    let id: String
    let name: String
    let transport: Transport
    let target: Target
}

/// Discovers capture devices (USB via usbmuxd, Wi-Fi via Bonjour) and opens connections.
/// Confined to `queue` (the session's core queue).
final class ConnectionManager {
    let queue: DispatchQueue

    var onDevicesChanged: (([DeviceEntry]) -> Void)?
    var onConnecting: ((DeviceEntry) -> Void)?
    var onConnectFailed: ((DeviceEntry, String) -> Void)?
    var onConnected: ((ByteStream, DeviceEntry) -> Void)?
    /// Asked before every automatic attempt (false while a link is up).
    var shouldConnect: () -> Bool = { true }

    var preferredDeviceID: String?
    var wifiEnabled = true {
        didSet { queue.async { self.wifiEnabled ? self.startBrowser() : self.stopBrowser() } }
    }

    private let watcher = UsbmuxDeviceWatcher()
    private var usbDevices: [Int: UsbmuxDeviceWatcher.Device] = [:]
    private var wifiServices: [String: NWEndpoint] = [:]
    private var browser: NWBrowser?
    private var timer: DispatchSourceTimer?
    private var connecting = false
    private var notBefore: [String: Date] = [:]
    private(set) var devices: [DeviceEntry] = []
    private var lastUsbmuxError: String?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    var hasUSBDevice: Bool { devices.contains { $0.transport == .usb } }

    func start() {
        watcher.onAttach = { [weak self] device in
            self?.queue.async {
                guard let self, device.viaUSB else { return }
                self.usbDevices[device.id] = device
                self.lastUsbmuxError = nil
                self.rebuild()
                self.tick()
            }
        }
        watcher.onDetach = { [weak self] id in
            self?.queue.async {
                self?.usbDevices[id] = nil
                self?.rebuild()
            }
        }
        watcher.onReset = { [weak self] in
            self?.queue.async {
                self?.usbDevices.removeAll()
                self?.rebuild()
            }
        }
        watcher.onError = { [weak self] message in
            self?.queue.async { self?.lastUsbmuxError = message }
        }
        watcher.start()
        if wifiEnabled { startBrowser() }

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 1.0)
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        watcher.stop()
        stopBrowser()
    }

    /// Retry immediately, ignoring back-off (e.g. user pressed "reconnect").
    func connectNow() {
        notBefore.removeAll()
        tick()
    }

    func backOff(_ id: String, seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        if let existing = notBefore[id], existing > deadline { return }
        notBefore[id] = deadline
    }

    /// Tries to open a USB tunnel without touching the current link. Completion on `queue` (nil on failure).
    func probeUSB(completion: @escaping (ByteStream?, DeviceEntry?) -> Void) {
        guard let entry = devices.first(where: { $0.transport == .usb }), case let .usb(deviceID) = entry.target else {
            completion(nil, nil)
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fd = try? Usbmux.connect(deviceID: deviceID, port: ZCamConst.port)
            self?.queue.async {
                if let fd {
                    completion(SocketStream(fd: fd), entry)
                } else {
                    completion(nil, nil)
                }
            }
        }
    }

    // MARK: Private

    private func tick() {
        guard !connecting, shouldConnect() else { return }
        let now = Date()
        let available = devices.filter { (notBefore[$0.id] ?? .distantPast) <= now }
        guard !available.isEmpty else { return }
        let pick: DeviceEntry?
        if let preferred = preferredDeviceID, let match = available.first(where: { $0.id == preferred }) {
            pick = match
        } else if preferredDeviceID != nil && devices.contains(where: { $0.id == preferredDeviceID }) {
            pick = nil   // preferred device exists but is backing off; wait for it
        } else {
            pick = available.first(where: { $0.transport == .usb }) ?? available.first
        }
        if let pick { connect(pick) }
    }

    private func connect(_ entry: DeviceEntry) {
        connecting = true
        onConnecting?(entry)
        switch entry.target {
        case .usb(let deviceID):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    let fd = try Usbmux.connect(deviceID: deviceID, port: ZCamConst.port)
                    let stream = SocketStream(fd: fd)
                    self?.queue.async {
                        guard let self else { return }
                        self.connecting = false
                        self.onConnected?(stream, entry)
                    }
                } catch {
                    self?.queue.async {
                        guard let self else { return }
                        self.connecting = false
                        self.backOff(entry.id, seconds: 1.5)
                        self.onConnectFailed?(entry, error.localizedDescription)
                    }
                }
            }
        case .wifi(let endpoint):
            let stream = NWStream(endpoint: endpoint)
            var settled = false
            let settle: (String?) -> Void = { [weak self] failure in
                guard let self, !settled else { return }
                settled = true
                self.connecting = false
                if let failure {
                    self.backOff(entry.id, seconds: 3)
                    stream.close(reason: failure)
                    self.onConnectFailed?(entry, failure)
                } else {
                    self.onConnected?(stream, entry)
                }
            }
            stream.onReady = { [weak self] in self?.queue.async { settle(nil) } }
            stream.onClose = { [weak self] reason in self?.queue.async { settle(reason) } }
            stream.open()
            queue.asyncAfter(deadline: .now() + 6) { settle("Wi-Fi 连接超时") }
        }
    }

    private func startBrowser() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjour(type: ZCamConst.bonjourType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var map: [String: NWEndpoint] = [:]
            for result in results {
                if case let .service(name, _, _, _) = result.endpoint {
                    map[name] = result.endpoint
                }
            }
            self.wifiServices = map
            self.rebuild()
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard let self, let b, b === self.browser else { return }
            if case .failed = state {
                b.cancel()
                self.browser = nil
                self.queue.asyncAfter(deadline: .now() + 3) { if self.wifiEnabled { self.startBrowser() } }
            }
        }
        browser = b
        b.start(queue: queue)
    }

    private func stopBrowser() {
        browser?.cancel()
        browser = nil
        wifiServices.removeAll()
        rebuild()
    }

    private func rebuild() {
        let usb = usbDevices.values.sorted { $0.id < $1.id }.map { d in
            DeviceEntry(id: "usb:\(d.serial)", name: "iPhone（USB）", transport: .usb, target: .usb(deviceID: d.id))
        }
        let wifi = wifiServices.keys.sorted().map { name in
            DeviceEntry(id: "wifi:\(name)", name: "\(name)（Wi-Fi）", transport: .wifi, target: .wifi(wifiServices[name]!))
        }
        let list = usb + wifi
        if list != devices {
            devices = list
            onDevicesChanged?(list)
        }
    }

    var usbmuxProblem: String? { lastUsbmuxError }
}
