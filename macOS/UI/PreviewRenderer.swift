import AppKit
import AVFoundation
import SwiftUI

/// Hardware-decoded live preview. `enqueue`/`flush` are safe to call from the core queue.
final class PreviewRenderer {
    let layer = AVSampleBufferDisplayLayer()
    private let lock = NSLock()
    private var waitingForKeyframe = true

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    func enqueue(_ sample: CMSampleBuffer) {
        let renderer = layer.sampleBufferRenderer
        let isKey = Self.isKeyframe(sample)
        lock.lock()
        defer { lock.unlock() }

        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            waitingForKeyframe = true
        }
        if waitingForKeyframe {
            guard isKey else { return }
            waitingForKeyframe = false
        }
        if renderer.isReadyForMoreMediaData {
            renderer.enqueue(sample)
        } else {
            // Dropping a reference frame would corrupt the picture; skip until the next keyframe instead.
            waitingForKeyframe = true
        }
    }

    func flush() {
        lock.lock()
        waitingForKeyframe = true
        lock.unlock()
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    private static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
              let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool else { return true }
        return !notSync
    }
}

/// Hosts the display layer in SwiftUI.
struct PreviewLayerView: NSViewRepresentable {
    let renderer: PreviewRenderer

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.attach(renderer.layer)
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {}

    final class HostView: NSView {
        private var videoLayer: CALayer?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func attach(_ video: CALayer) {
            video.removeFromSuperlayer()
            layer?.addSublayer(video)
            videoLayer = video
            needsLayout = true
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoLayer?.frame = bounds
            CATransaction.commit()
        }
    }
}

/// Rectangle of the video inside a container when aspect-fitted.
func aspectFitRect(aspect: CGFloat, in size: CGSize) -> CGRect {
    guard aspect > 0, size.width > 0, size.height > 0 else { return .zero }
    if size.width / size.height > aspect {
        let w = size.height * aspect
        return CGRect(x: (size.width - w) / 2, y: 0, width: w, height: size.height)
    } else {
        let h = size.width / aspect
        return CGRect(x: 0, y: (size.height - h) / 2, width: size.width, height: h)
    }
}
