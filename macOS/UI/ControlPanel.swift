import SwiftUI

struct ControlPanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                DeviceSection()
                FormatSection()
                LensSection()
                FocusExposureSection()
                AssistSection()
            }
            .padding(14)
        }
        .scrollIndicators(.automatic)
    }
}

// MARK: - Building blocks

struct PanelSection<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.06)))
    }
}

private struct InfoRow: View {
    let label: String
    let value: String
    var tint: Color = .primary

    var body: some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).foregroundStyle(tint).monospacedDigit()
        }
        .font(.system(size: 12))
    }
}

// MARK: - Device

private struct DeviceSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection(title: "设备连接", systemImage: "iphone.gen3") {
            HStack(spacing: 8) {
                Circle().fill(dotColor).frame(width: 9, height: 9)
                Text(connectionText)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(2)
                Spacer()
                Button {
                    model.reconnect()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("重新连接")
                .disabled(model.isRecording)
            }

            if model.snapshot.devices.count > 1 {
                Picker("设备", selection: Binding(
                    get: { model.snapshot.selectedDeviceID ?? "" },
                    set: { model.selectDevice($0.isEmpty ? nil : $0) }
                )) {
                    Text("自动（优先 USB）").tag("")
                    ForEach(model.snapshot.devices) { d in
                        Text(d.name).tag(d.id)
                    }
                }
                .pickerStyle(.menu)
                .disabled(model.isRecording)
            }

            if let s = model.status {
                VStack(spacing: 4) {
                    InfoRow(label: "电量", value: s.batteryLevel >= 0 ? "\(Int(s.batteryLevel * 100))%\(s.charging ? " · 充电中" : "")" : "—",
                            tint: s.batteryLevel >= 0 && s.batteryLevel < 0.2 && !s.charging ? .orange : .primary)
                    InfoRow(label: "机身温度", value: Fmt.thermal(s.thermalState), tint: s.thermalState >= 2 ? .orange : .primary)
                    InfoRow(label: "实时画面", value: String(format: "%.0f fps · %.0f Mbps", model.snapshot.receiveFps, model.snapshot.receiveMbps))
                    if s.queuedMs > 300 || s.droppedNetworkFrames > 0 {
                        InfoRow(label: "传输积压 / 丢帧", value: "\(s.queuedMs) ms / \(s.droppedNetworkFrames)", tint: .orange)
                    }
                }
                if s.lowPowerMode {
                    Text("iPhone 开启了低电量模式，可能限制性能，建议关闭").font(.caption).foregroundStyle(.orange)
                }
                if s.thermalState >= 2 {
                    Text("iPhone 偏热：建议取下手机壳，或改用 4K 30fps").font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }

    private var dotColor: Color {
        switch model.snapshot.connection {
        case .connected: return model.snapshot.receivingVideo ? .green : .yellow
        case .connecting: return .yellow
        case .searching: return .gray
        case .incompatible: return .red
        }
    }

    private var connectionText: String {
        switch model.snapshot.connection {
        case .connected(let transport, let name): return "\(name) · \(transport.label)"
        case .connecting(let name): return "正在连接 \(name)…"
        case .searching: return "未连接"
        case .incompatible: return "版本不一致"
        }
    }
}

// MARK: - Format

private struct FormatSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection(title: "画面格式", systemImage: "film") {
            let locked = model.isRecording
            Picker("分辨率", selection: Binding(get: { model.config.preset }, set: { model.setPreset($0) })) {
                ForEach(VideoPreset.allCases) { p in Text(p.label).tag(p) }
            }
            .disabled(locked)

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("码率").font(.system(size: 12))
                    Spacer()
                    Text("\(Int(model.config.bitrateMbps)) Mbps · 每分钟约 \(Int(model.config.bitrateMbps * 60 / 8)) MB")
                        .font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
                }
                Slider(value: Binding(get: { model.config.bitrateMbps }, set: { v in
                    var c = model.config
                    c.bitrateMbps = v.rounded()
                    model.config = c
                }), in: model.config.preset.bitrateRange, step: 1)
            }

            Picker("方向", selection: Binding(get: { model.config.rotation }, set: { v in
                var c = model.config
                c.rotation = v
                model.config = c
            })) {
                ForEach(OutputRotation.allCases) { r in Text(r.label).tag(r) }
            }
            .disabled(locked)

            Toggle("录制 iPhone 麦克风声音", isOn: Binding(get: { model.config.audioEnabled }, set: { v in
                var c = model.config
                c.audioEnabled = v
                model.config = c
            }))
            .disabled(locked)

            Toggle("视频防抖（手持时开启，架在支架上建议关闭）", isOn: Binding(get: { model.config.stabilization }, set: { v in
                var c = model.config
                c.stabilization = v
                model.config = c
            }))
            .disabled(locked)

            if model.config.audioEnabled {
                AudioMeter(level: model.snapshot.audioLevel)
            }
            if locked {
                Text("录制中只能调整码率").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct AudioMeter: View {
    let level: Float

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "mic.fill").font(.system(size: 11)).foregroundStyle(.secondary)
            GeometryReader { geo in
                let fraction = CGFloat(max(0, min(1, (level + 60) / 60)))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(level > -6 ? Color.red : (level > -18 ? Color.yellow : Color.green))
                        .frame(width: geo.size.width * fraction)
                }
            }
            .frame(height: 6)
        }
    }
}

// MARK: - Lens

private struct LensSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection(title: "镜头与变焦", systemImage: "camera.aperture") {
            let s = model.status
            let stops = s?.lensStops ?? [0.5, 1, 2, 5]
            HStack(spacing: 6) {
                ForEach(Array(stops.enumerated()), id: \.offset) { index, stop in
                    Button {
                        model.setZoom(stop, smooth: true)
                    } label: {
                        Text(Fmt.zoom(stop))
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(abs((s?.zoom ?? 1) - stop) < 0.05 ? .accentColor : .gray)
                    .help("快捷键 \(index + 1)")
                }
            }
            .disabled(s == nil)

            let minZ = max(0.1, s?.minZoom ?? 0.5)
            let maxZ = max(minZ + 0.1, min(15, s?.maxZoom ?? 10))
            HStack {
                Text(Fmt.zoom(model.zoomSlider)).font(.system(size: 12, weight: .semibold)).monospacedDigit().frame(width: 44, alignment: .leading)
                Slider(value: Binding(
                    get: { log(model.zoomSlider / minZ) / log(maxZ / minZ) },
                    set: { t in model.zoomSliderChanged(minZ * pow(maxZ / minZ, t)) }
                ), in: 0...1)
            }
            .disabled(s == nil)

            Toggle("自动微距切换", isOn: Binding(get: { s?.autoMacro ?? false }, set: { model.send(.setAutoMacro(enabled: $0)) }))
                .disabled(s == nil)
            Text("关闭时使用独立物理镜头（支持手动对焦和 50Hz 防频闪，靠近拍摄绝不跳超广角）。")
                .font(.caption).foregroundStyle(.secondary)
            if let s, !s.activeLens.isEmpty {
                InfoRow(label: "当前镜头", value: s.activeLens)
            }
        }
    }
}

// MARK: - Focus / exposure / white balance

private struct FocusExposureSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection(title: "对焦 · 曝光 · 白平衡", systemImage: "camera.metering.center.weighted") {
            let s = model.status
            Picker("对焦", selection: Binding(get: { s?.focusMode ?? .continuous }, set: { model.send(.setFocusMode(mode: $0)) })) {
                Text("自动对焦").tag(FocusMode.continuous)
                Text("锁定对焦").tag(FocusMode.locked)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            HStack {
                Text("手动").font(.system(size: 12)).foregroundStyle(.secondary)
                Slider(value: Binding(get: { model.lensPositionSlider }, set: { model.lensPositionChanged($0) }), in: 0...1)
                Text("远").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Text("单击预览画面可对该位置对焦；拖动滑块会自动切到锁定对焦。按 F 锁定/解锁。")
                .font(.caption).foregroundStyle(.secondary)

            Divider()

            Picker("曝光", selection: Binding(get: { s?.exposureMode ?? .continuous }, set: { model.send(.setExposureMode(mode: $0)) })) {
                Text("自动").tag(ExposureMode.continuous)
                Text("锁定").tag(ExposureMode.locked)
                Text("防频闪").tag(ExposureMode.antiFlicker50)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            HStack {
                Text(String(format: "%+.1f EV", model.evSlider)).font(.system(size: 12)).monospacedDigit().frame(width: 56, alignment: .leading)
                Slider(value: Binding(get: { model.evSlider }, set: { model.evChanged($0) }),
                       in: Double(max(-3, s?.minExposureBias ?? -3))...Double(min(3, s?.maxExposureBias ?? 3)))
                Button("0") { model.evChanged(0) }.buttonStyle(.borderless).font(.system(size: 11))
            }
            if let s {
                InfoRow(label: "ISO / 快门", value: "\(Int(s.iso)) · \(Fmt.shutter(s.exposureDuration))")
            }
            if s?.exposureMode == .antiFlicker50 {
                Text("防频闪：快门固定为 1/50 或 1/100 秒，消除 50 Hz 灯光下的滚动条纹；亮度用 EV 调整。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Divider()

            Picker("白平衡", selection: Binding(get: { s?.whiteBalanceMode ?? .continuous }, set: { model.send(.setWhiteBalance(mode: $0)) })) {
                Text("自动白平衡").tag(WhiteBalanceMode.continuous)
                Text("锁定白平衡").tag(WhiteBalanceMode.locked)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if s?.torchAvailable == true {
                HStack {
                    Image(systemName: model.torchSlider > 0 ? "flashlight.on.fill" : "flashlight.off.fill")
                        .foregroundStyle(model.torchSlider > 0 ? .yellow : .secondary)
                    Slider(value: Binding(get: { model.torchSlider }, set: { model.torchChanged($0) }), in: 0...1)
                    Button("关") { model.torchChanged(0) }.buttonStyle(.borderless).font(.system(size: 11))
                }
                .help("补光灯亮度（长时间开启会让 iPhone 发热）")
            }
        }
        .disabled(model.status == nil)
    }
}

// MARK: - Assist

private struct AssistSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection(title: "取景辅助", systemImage: "squareshape.split.3x3") {
            Toggle("九宫格（G）", isOn: $model.showGrid)
            Toggle("竖版安全框（横版画面中间 9:16 区域）", isOn: $model.showSafeFrame)
                .disabled(model.videoAspect <= 1)
            Picker("放大查焦（Z）", selection: $model.zoomCheck) {
                Text("1×").tag(CGFloat(1))
                Text("2×").tag(CGFloat(2))
                Text("4×").tag(CGFloat(4))
            }
            .pickerStyle(.segmented)
            Text("先单击要检查的位置，再按 Z 放大，确认主板文字、纹理是否清晰。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
