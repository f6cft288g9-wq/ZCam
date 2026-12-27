import SwiftUI

/// Live preview with overlays, click-to-focus and zoom-check (magnify around a point to judge focus).
struct PreviewArea: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let zoom = model.zoomCheck
            let anchor = model.zoomCheckAnchor
            // The inner preview is scaled up and shifted so that `anchor` stays fixed on screen.
            let innerSize = CGSize(width: size.width * zoom, height: size.height * zoom)
            let origin = CGPoint(x: -(innerSize.width - size.width) * anchor.x, y: -(innerSize.height - size.height) * anchor.y)
            let videoRect = aspectFitRect(aspect: model.videoAspect, in: size)

            ZStack(alignment: .topLeading) {
                Color.black
                PreviewLayerView(renderer: model.preview)
                    .frame(width: innerSize.width, height: innerSize.height)
                    .offset(x: origin.x, y: origin.y)

                if zoom == 1 && model.snapshot.receivingVideo {
                    OverlayCanvas(videoRect: videoRect, showGrid: model.showGrid, showSafe: model.showSafeFrame && model.videoAspect > 1)
                        .allowsHitTesting(false)
                }
                if let marker = model.focusMarker, zoom == 1 {
                    FocusMarker()
                        .position(x: videoRect.minX + marker.x * videoRect.width, y: videoRect.minY + marker.y * videoRect.height)
                        .allowsHitTesting(false)
                }
                if !model.snapshot.receivingVideo {
                    PlaceholderView()
                        .frame(width: size.width, height: size.height)
                }
                if zoom > 1 {
                    Text("放大查焦 \(Int(zoom))×  ·  按 Z 切换")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(12)
                }
                if model.isRecording {
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(Color.red.opacity(0.85), lineWidth: 3)
                        .frame(width: size.width, height: size.height)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture(count: 1).onEnded { value in
                    handleTap(value.location, size: size, zoom: zoom, origin: origin)
                }
            )
            .help("单击画面：对该位置对焦并测光")
        }
    }

    private func handleTap(_ p: CGPoint, size: CGSize, zoom: CGFloat, origin: CGPoint) {
        guard model.snapshot.receivingVideo else { return }
        // Undo the zoom-check transform, then map into the aspect-fitted video rect.
        let inner = CGPoint(x: (p.x - origin.x) / zoom, y: (p.y - origin.y) / zoom)
        let rect = aspectFitRect(aspect: model.videoAspect, in: size)
        guard rect.width > 0, rect.contains(inner) else { return }
        let nx = (inner.x - rect.minX) / rect.width
        let ny = (inner.y - rect.minY) / rect.height
        if zoom == 1 {
            model.zoomCheckAnchor = CGPoint(x: (rect.minX + nx * rect.width) / size.width, y: (rect.minY + ny * rect.height) / size.height)
        }
        model.focus(at: CGPoint(x: nx, y: ny))
    }
}

private struct OverlayCanvas: View {
    let videoRect: CGRect
    let showGrid: Bool
    let showSafe: Bool

    var body: some View {
        Canvas { ctx, _ in
            let r = videoRect
            guard r.width > 0 else { return }
            if showGrid {
                var path = Path()
                for i in 1...2 {
                    let x = r.minX + r.width * CGFloat(i) / 3
                    let y = r.minY + r.height * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: r.minY)); path.addLine(to: CGPoint(x: x, y: r.maxY))
                    path.move(to: CGPoint(x: r.minX, y: y)); path.addLine(to: CGPoint(x: r.maxX, y: y))
                }
                ctx.stroke(path, with: .color(.white.opacity(0.35)), lineWidth: 1)
            }
            if showSafe {
                // Centre 9:16 region of a 16:9 frame: what survives in a vertical cut.
                let w = r.height * 9 / 16
                let safe = CGRect(x: r.midX - w / 2, y: r.minY, width: w, height: r.height)
                ctx.fill(Path(CGRect(x: r.minX, y: r.minY, width: safe.minX - r.minX, height: r.height)), with: .color(.black.opacity(0.35)))
                ctx.fill(Path(CGRect(x: safe.maxX, y: r.minY, width: r.maxX - safe.maxX, height: r.height)), with: .color(.black.opacity(0.35)))
                ctx.stroke(Path(safe), with: .color(Color(red: 0.51, green: 0.96, blue: 0.86)), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            }
        }
    }
}

private struct FocusMarker: View {
    @State private var scale: CGFloat = 1.4

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(Color.yellow, lineWidth: 2)
            .frame(width: 70, height: 70)
            .scaleEffect(scale)
            .onAppear { withAnimation(.easeOut(duration: 0.25)) { scale = 1 } }
    }
}

private struct PlaceholderView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(.white.opacity(0.75))
            Text(title)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
            Text(detail)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            if !model.isConnected {
                VStack(alignment: .leading, spacing: 6) {
                    Label("用支持数据传输的 USB-C 线连接 iPhone 和 Mac", systemImage: "cable.connector")
                    Label("在 iPhone 上打开「Z录相机」并保持在前台", systemImage: "iphone")
                    Label("第一次连接时在 iPhone 上点「信任此电脑」", systemImage: "checkmark.shield")
                }
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.65))
                .padding(.top, 6)
            }
        }
        .padding(30)
    }

    private var icon: String {
        switch model.snapshot.connection {
        case .connected: return "video.badge.ellipsis"
        case .incompatible: return "exclamationmark.triangle"
        default: return "cable.connector.horizontal"
        }
    }

    private var title: String {
        switch model.snapshot.connection {
        case .searching: return "等待 iPhone 连接"
        case .connecting(let name): return "正在连接 \(name)…"
        case .connected: return model.status?.interruption != nil ? "iPhone 画面已暂停" : "正在启动相机…"
        case .incompatible: return "两端版本不一致"
        }
    }

    private var detail: String {
        switch model.snapshot.connection {
        case .searching(let s): return s
        case .connecting: return "请稍候"
        case .connected:
            if let reason = model.status?.interruption { return "原因：\(reason)。回到 Z录相机 后会自动恢复。" }
            return "如果长时间没有画面，请确认 iPhone 上的 Z录相机 在前台运行"
        case .incompatible(let s): return s
        }
    }
}
