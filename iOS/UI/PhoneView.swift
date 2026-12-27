import SwiftUI

struct PhoneView: View {
    @EnvironmentObject var controller: PhoneController

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.04, green: 0.10, blue: 0.14), Color.black], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            VStack(spacing: 22) {
                header
                Spacer(minLength: 0)
                statusCard
                warnings
                Spacer(minLength: 0)
                footer
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)

            if controller.dimmed {
                DimOverlay()
            }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Z录相机").font(.system(size: 26, weight: .bold))
                Text("拍摄画面直接保存到 Mac").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Spacer()
            if case .connected = controller.linkState {
                Button {
                    controller.dimmed = true
                } label: {
                    Label("息屏", systemImage: "moon.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                .foregroundStyle(.white)
            }
        }
    }

    @ViewBuilder
    private var statusCard: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(stateColor.opacity(0.18))
                    .frame(width: 150, height: 150)
                Circle()
                    .stroke(stateColor.opacity(0.6), lineWidth: 2)
                    .frame(width: 150, height: 150)
                Image(systemName: stateIcon)
                    .font(.system(size: 54, weight: .medium))
                    .foregroundStyle(stateColor)
            }
            Text(stateTitle)
                .font(.system(size: 22, weight: .semibold))
                .multilineTextAlignment(.center)
            if let since = controller.recordingSince {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Fmt.duration(context.date.timeIntervalSince(since)))
                        .font(.system(size: 34, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.red)
                }
            }
            Text(stateDetail)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var warnings: some View {
        VStack(spacing: 10) {
            if !controller.cameraAllowed {
                WarningRow(icon: "camera.fill", text: "没有相机权限，Mac 收不到画面") {
                    Button("去设置") { controller.openSettings() }
                }
            }
            if !controller.micAllowed {
                WarningRow(icon: "mic.slash.fill", text: "没有麦克风权限，录像将没有声音") {
                    Button("去设置") { controller.openSettings() }
                }
            }
            if let error = controller.errorMessage {
                WarningRow(icon: "exclamationmark.triangle.fill", text: error) { EmptyView() }
            }
            if let reason = controller.interruption {
                WarningRow(icon: "pause.circle.fill", text: "画面暂停：\(reason)") { EmptyView() }
            }
            if controller.thermalState == .serious || controller.thermalState == .critical {
                WarningRow(icon: "thermometer.high", text: "iPhone 温度偏高，建议取下手机壳或降低到 4K 30fps") { EmptyView() }
            }
            if ProcessInfo.processInfo.isLowPowerModeEnabled {
                WarningRow(icon: "battery.25", text: "低电量模式会限制性能，录制前建议关闭") { EmptyView() }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Tip(icon: "cable.connector", text: "用 USB-C 数据线连接 Mac 最稳定，同时给 iPhone 充电")
            Tip(icon: "iphone", text: "录制时请保持本应用在前台，可以用「息屏」降低亮度和发热")
            Tip(icon: "moon.zzz", text: "建议打开「勿扰模式」，避免来电打断录制")
            Tip(icon: "internaldrive", text: "视频保存在 Mac 上，不占用 iPhone 存储空间")
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))
    }

    // MARK: State text

    private var stateColor: Color {
        if controller.recordingSince != nil { return .red }
        switch controller.linkState {
        case .connected: return controller.interruption == nil ? .green : .orange
        default: return .gray
        }
    }

    private var stateIcon: String {
        if controller.recordingSince != nil { return "record.circle" }
        switch controller.linkState {
        case .connected(let usb): return usb ? "cable.connector" : "wifi"
        default: return "desktopcomputer"
        }
    }

    private var stateTitle: String {
        if controller.recordingSince != nil { return "Mac 正在录制" }
        switch controller.linkState {
        case .starting: return "正在启动…"
        case .waiting: return "等待 Mac 连接"
        case .connected(let usb):
            let mac = controller.macName.isEmpty ? "Mac" : controller.macName
            return "已连接 \(mac)\n\(usb ? "USB 有线" : "Wi-Fi")"
        }
    }

    private var stateDetail: String {
        switch controller.linkState {
        case .starting, .waiting:
            return "在 Mac 上打开「Z录相机」，并用数据线连接这台 iPhone。\n\(controller.listenerDetail)"
        case .connected:
            if controller.streaming {
                return "画面传输中：\(controller.streamDescription)\n请在 Mac 上操作镜头、对焦和录制"
            }
            return "正在启动相机…"
        }
    }
}

private struct WarningRow<Accessory: View>: View {
    let icon: String
    let text: String
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(.orange)
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            accessory.font(.system(size: 13, weight: .semibold))
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.orange.opacity(0.12)))
    }
}

private struct Tip: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).frame(width: 16)
            Text(text)
        }
    }
}

/// Black screen with minimal brightness. Tap to wake.
private struct DimOverlay: View {
    @EnvironmentObject var controller: PhoneController

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 8) {
                if controller.recordingSince != nil {
                    Circle().fill(Color.red.opacity(0.5)).frame(width: 10, height: 10)
                }
                Text("息屏中 · 轻点屏幕恢复")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.18))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { controller.dimmed = false }
    }
}
