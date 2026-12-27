import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                PreviewArea()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                RecordBar()
            }
            Divider()
            ControlPanel()
                .frame(width: 340)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 1080, minHeight: 680)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .top) { ToastStack().padding(.top, 10) }
        .background(ShortcutButtons())
    }
}

/// Recording controls along the bottom of the preview.
private struct RecordBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let rec = model.snapshot.recording
        HStack(spacing: 16) {
            Button {
                model.toggleRecording()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: model.isRecording ? "stop.fill" : "record.circle")
                        .font(.system(size: 16, weight: .bold))
                    Text(model.isRecording ? "停止录制" : "开始录制")
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(width: 150, height: 36)
                .foregroundStyle(.white)
                .background(RoundedRectangle(cornerRadius: 8).fill(model.isRecording ? Color.red : Color.red.opacity(canRecord ? 0.9 : 0.35)))
            }
            .buttonStyle(.plain)
            .disabled(!canRecord && !model.isRecording)
            .help("快捷键：空格")

            if model.isRecording {
                HStack(spacing: 6) {
                    Circle().fill(Color.red).frame(width: 10, height: 10)
                        .opacity(Int(Date().timeIntervalSince1970 * 2) % 2 == 0 ? 1 : 0.35)
                    Text(Fmt.duration(rec.duration)).font(.system(size: 20, weight: .semibold, design: .monospaced))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(Fmt.bytes(rec.bytes)) · 第 \(rec.part) 段\(rec.gaps > 0 ? " · 间隙 \(rec.gaps)" : "")")
                        .font(.system(size: 12)).monospacedDigit()
                    Text(phaseText(rec.phase))
                        .font(.system(size: 11))
                        .foregroundStyle(isSuspended(rec.phase) ? Color.orange : Color.secondary)
                        .lineLimit(1)
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(model.config.preset.label) · \(model.config.rotation.label) · \(Int(model.config.bitrateMbps)) Mbps")
                        .font(.system(size: 12, weight: .medium))
                    Text("剩余空间 \(Fmt.bytes(model.snapshot.freeBytes)) · 可录 \(model.remainingRecordTime)")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 6) {
                    Label {
                        Text(model.saveFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: "folder").foregroundStyle(.secondary)
                    }
                    .font(.system(size: 11))
                    .frame(maxWidth: 300, alignment: .trailing)
                    .help(model.saveFolder.path)
                    Button("更改…") { model.chooseFolder() }.disabled(model.isRecording)
                    Button("打开") { model.revealFolder() }
                }
                HStack(spacing: 10) {
                    Toggle("断线后自动续录", isOn: $model.autoResume).toggleStyle(.checkbox).font(.system(size: 11))
                    if let last = model.lastSavedFile {
                        Button {
                            model.reveal(last)
                        } label: {
                            Label(last.lastPathComponent, systemImage: "checkmark.circle")
                                .font(.system(size: 11)).lineLimit(1)
                        }
                        .buttonStyle(.link)
                        .help(model.lastSavedSummary)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .top) { Divider() }
    }

    private var canRecord: Bool { model.isConnected && model.snapshot.receivingVideo }

    private func isSuspended(_ phase: RecordingInfo.Phase) -> Bool {
        if case .suspended = phase { return true }
        return false
    }

    private func phaseText(_ phase: RecordingInfo.Phase) -> String {
        switch phase {
        case .idle: return ""
        case .starting: return "等待关键帧…"
        case .recording: return model.snapshot.recording.fileURL?.lastPathComponent ?? "录制中"
        case .suspended(let reason): return reason
        case .finishing: return "正在保存…"
        }
    }
}

private struct ToastStack: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 6) {
            ForEach(model.toasts) { toast in
                HStack(spacing: 8) {
                    Image(systemName: icon(toast.kind)).foregroundStyle(color(toast.kind))
                    Text(toast.text).font(.system(size: 12)).lineLimit(3)
                    Button {
                        model.dismissToast(toast)
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .shadow(radius: 4, y: 2)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(maxWidth: 560)
        .animation(.easeInOut(duration: 0.2), value: model.toasts)
    }

    private func icon(_ kind: AppModel.Toast.Kind) -> String {
        switch kind {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        case .success: return "checkmark.circle.fill"
        }
    }

    private func color(_ kind: AppModel.Toast.Kind) -> Color {
        switch kind {
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        case .success: return .green
        }
    }
}

/// Invisible buttons that provide keyboard shortcuts.
private struct ShortcutButtons: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ZStack {
            Button("") { model.toggleRecording() }.keyboardShortcut(.space, modifiers: [])
            Button("") { model.toggleFocusLock() }.keyboardShortcut("f", modifiers: [])
            Button("") { model.showGrid.toggle() }.keyboardShortcut("g", modifiers: [])
            Button("") { model.cycleZoomCheck() }.keyboardShortcut("z", modifiers: [])
            Button("") { model.selectLensStop(0) }.keyboardShortcut("1", modifiers: [])
            Button("") { model.selectLensStop(1) }.keyboardShortcut("2", modifiers: [])
            Button("") { model.selectLensStop(2) }.keyboardShortcut("3", modifiers: [])
            Button("") { model.selectLensStop(3) }.keyboardShortcut("4", modifiers: [])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}
