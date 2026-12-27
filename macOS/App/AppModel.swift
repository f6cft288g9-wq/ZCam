import AppKit
import AVFoundation
import Combine
import Foundation
import SwiftUI

/// UI-facing model. Bridges the core `SessionController` (background queue) to SwiftUI (main thread).
final class AppModel: ObservableObject {
    struct Toast: Identifiable, Equatable {
        enum Kind { case info, warning, error, success }
        let id = UUID()
        let kind: Kind
        let text: String
    }

    // Published state
    @Published private(set) var snapshot = CoreSnapshot()
    @Published var config: CaptureConfig {
        didSet {
            guard config != oldValue else { return }
            saveSettings()
            session.updateConfig(config)
        }
    }
    @Published var autoResume: Bool {
        didSet {
            UserDefaults.standard.set(autoResume, forKey: Keys.autoResume)
            session.setAutoResume(autoResume)
        }
    }
    @Published private(set) var saveFolder: URL
    @Published private(set) var toasts: [Toast] = []
    @Published private(set) var lastSavedFile: URL?
    @Published private(set) var lastSavedSummary: String = ""
    @Published private(set) var recentFiles: [URL] = []

    // Overlays (UI only)
    @Published var showGrid: Bool = UserDefaults.standard.object(forKey: Keys.grid) as? Bool ?? true {
        didSet { UserDefaults.standard.set(showGrid, forKey: Keys.grid) }
    }
    @Published var showSafeFrame: Bool = UserDefaults.standard.object(forKey: Keys.safe) as? Bool ?? false {
        didSet { UserDefaults.standard.set(showSafeFrame, forKey: Keys.safe) }
    }
    @Published var zoomCheck: CGFloat = 1
    @Published var zoomCheckAnchor = CGPoint(x: 0.5, y: 0.5)
    @Published var focusMarker: CGPoint?

    // Live control values (sliders), kept locally for smooth dragging
    @Published var zoomSlider: Double = 1
    @Published var lensPositionSlider: Double = 0.5
    @Published var evSlider: Double = 0
    @Published var torchSlider: Double = 0

    let session: SessionController
    let preview = PreviewRenderer()

    private var throttles: [String: DispatchWorkItem] = [:]
    private var lastSent: [String: Date] = [:]
    private var userAdjusting: [String: Date] = [:]

    private enum Keys {
        static let config = "captureConfig"
        static let folder = "saveFolder"
        static let autoResume = "autoResume"
        static let grid = "showGrid"
        static let safe = "showSafeFrame"
    }

    static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Z录相机素材", isDirectory: true)
    }

    init() {
        let defaults = UserDefaults.standard
        var cfg = CaptureConfig()
        if let data = defaults.data(forKey: Keys.config), let saved = try? JSONDecoder().decode(CaptureConfig.self, from: data) {
            cfg = saved
        }
        let folder = defaults.string(forKey: Keys.folder).map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultFolder
        let resume = defaults.object(forKey: Keys.autoResume) as? Bool ?? true

        self.config = cfg
        self.autoResume = resume
        self.saveFolder = folder
        self.session = SessionController(saveFolder: folder)

        session.previewSink = { [preview] sample in preview.enqueue(sample) }
        session.onPreviewReset = { [preview] in preview.flush() }
        session.onSnapshot = { [weak self] snap in
            DispatchQueue.main.async { self?.apply(snap) }
        }
        session.onNotice = { [weak self] notice in
            DispatchQueue.main.async { self?.handle(notice) }
        }
        session.start(config: cfg, autoResume: resume)
        refreshRecentFiles()
    }

    // MARK: Derived

    var isRecording: Bool { snapshot.recording.isBusy }
    var status: DeviceStatus? { snapshot.status }
    var isConnected: Bool { snapshot.connection.isConnected }

    var videoAspect: CGFloat {
        if snapshot.videoWidth > 0 && snapshot.videoHeight > 0 {
            return CGFloat(snapshot.videoWidth) / CGFloat(snapshot.videoHeight)
        }
        return CGFloat(config.outputWidth) / CGFloat(config.outputHeight)
    }

    /// Estimated remaining recording time at the configured bitrate.
    var remainingRecordTime: String {
        let usable = max(0, snapshot.freeBytes - SessionController.minFreeBytesWhileRecording)
        let bytesPerSecond = config.bitrateMbps * 1_000_000 / 8 + 32_000
        let seconds = Double(usable) / bytesPerSecond
        let hours = Int(seconds / 3600)
        let minutes = Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)
        return hours > 0 ? "约 \(hours) 小时 \(minutes) 分钟" : "约 \(minutes) 分钟"
    }

    // MARK: Actions

    func toggleRecording() {
        if isRecording {
            session.stopRecording()
        } else {
            session.startRecording()
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = saveFolder
        panel.prompt = "选择"
        panel.message = "选择录制文件的保存位置（建议不要选 iCloud 同步的「桌面」或「文稿」）"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if url.path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop").path)
            || url.path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents").path) {
            push(.warning, "提示：这台 Mac 的「桌面」和「文稿」开启了 iCloud 同步，4K 素材会占用 iCloud 空间并持续上传。")
        }
        saveFolder = url
        UserDefaults.standard.set(url.path, forKey: Keys.folder)
        session.setSaveFolder(url)
        refreshRecentFiles()
    }

    func revealFolder() {
        try? FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(saveFolder)
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func setPreset(_ preset: VideoPreset) {
        var c = config
        c.preset = preset
        c.bitrateMbps = preset.defaultBitrateMbps
        config = c
    }

    func selectDevice(_ id: String?) { session.selectDevice(id) }
    func reconnect() { session.reconnect() }

    func setZoom(_ factor: Double, smooth: Bool) {
        zoomSlider = factor
        markAdjusting("zoom")
        session.send(.setZoom(factor: factor, smooth: smooth))
    }

    func zoomSliderChanged(_ value: Double) {
        zoomSlider = value
        markAdjusting("zoom")
        throttle("zoom") { [weak self] in self?.session.send(.setZoom(factor: value, smooth: false)) }
    }

    func lensPositionChanged(_ value: Double) {
        lensPositionSlider = value
        markAdjusting("lens")
        throttle("lens") { [weak self] in self?.session.send(.setLensPosition(position: Float(value))) }
    }

    func evChanged(_ value: Double) {
        evSlider = value
        markAdjusting("ev")
        throttle("ev") { [weak self] in self?.session.send(.setExposureBias(ev: Float(value))) }
    }

    func torchChanged(_ value: Double) {
        torchSlider = value
        markAdjusting("torch")
        throttle("torch") { [weak self] in self?.session.send(.setTorch(level: Float(value))) }
    }

    func send(_ command: CameraCommand) { session.send(command) }

    /// Point is normalized in the output video (0...1, origin top-left).
    func focus(at point: CGPoint) {
        session.send(.focusAt(x: Double(point.x), y: Double(point.y)))
        focusMarker = point
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            if self?.focusMarker == point { self?.focusMarker = nil }
        }
    }

    func cycleZoomCheck() {
        zoomCheck = zoomCheck >= 4 ? 1 : zoomCheck * 2
    }

    func toggleFocusLock() {
        guard let s = status else { return }
        session.send(.setFocusMode(mode: s.focusMode == .locked ? .continuous : .locked))
    }

    func selectLensStop(_ index: Int) {
        guard let stops = status?.lensStops, index < stops.count else { return }
        setZoom(stops[index], smooth: true)
    }

    func shutdown(completion: @escaping () -> Void) {
        session.shutdown { DispatchQueue.main.async(execute: completion) }
    }

    func dismissToast(_ toast: Toast) {
        toasts.removeAll { $0.id == toast.id }
    }

    // MARK: Private

    private func apply(_ snap: CoreSnapshot) {
        snapshot = snap
        guard let s = snap.status else { return }
        // Follow the device's values unless the user is dragging the slider right now.
        if !isAdjusting("zoom") { zoomSlider = s.zoom }
        if !isAdjusting("lens") { lensPositionSlider = Double(s.lensPosition) }
        if !isAdjusting("ev") { evSlider = Double(s.exposureBias) }
        if !isAdjusting("torch") { torchSlider = Double(s.torchLevel) }
    }

    private func handle(_ notice: CoreNotice) {
        switch notice {
        case .info(let s): push(.info, s)
        case .warning(let s): push(.warning, s)
        case .error(let s): push(.error, s)
        case .fileSaved(let url, let summary, let ok):
            lastSavedFile = url
            lastSavedSummary = summary
            push(ok ? .success : .warning, ok ? "已保存 \(url.lastPathComponent)（校验通过）" : "已保存 \(url.lastPathComponent)，但校验发现问题")
            refreshRecentFiles()
        }
    }

    private func push(_ kind: Toast.Kind, _ text: String) {
        let toast = Toast(kind: kind, text: text)
        toasts.append(toast)
        if toasts.count > 4 { toasts.removeFirst(toasts.count - 4) }
        let lifetime: Double = kind == .error ? 8 : 4.5
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime) { [weak self] in
            self?.toasts.removeAll { $0.id == toast.id }
        }
    }

    private func refreshRecentFiles() {
        let folder = saveFolder
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
            let movies = urls.filter { $0.pathExtension.lowercased() == "mov" }
                .sorted {
                    let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return a > b
                }
            DispatchQueue.main.async { self?.recentFiles = Array(movies.prefix(5)) }
        }
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Keys.config)
        }
    }

    private func markAdjusting(_ key: String) { userAdjusting[key] = Date() }

    private func isAdjusting(_ key: String) -> Bool {
        guard let t = userAdjusting[key] else { return false }
        return Date().timeIntervalSince(t) < 1.2
    }

    /// Sends at most every 60 ms, always delivering the final value.
    private func throttle(_ key: String, _ action: @escaping () -> Void) {
        throttles[key]?.cancel()
        let now = Date()
        if let last = lastSent[key], now.timeIntervalSince(last) < 0.06 {
            let work = DispatchWorkItem { [weak self] in
                self?.lastSent[key] = Date()
                action()
            }
            throttles[key] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
        } else {
            lastSent[key] = now
            action()
        }
    }
}
