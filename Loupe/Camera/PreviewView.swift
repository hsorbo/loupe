@preconcurrency import AVFoundation
import SwiftUI

/// Live video from the capture session, aspect-fit. While `aspect` is set,
/// the window's content keeps that aspect ratio; the video fills the whole
/// window, with the sidebar floating over it.
struct PreviewView: NSViewRepresentable {
    let session: AVCaptureSession
    var aspect: CGSize?

    func makeNSView(context: Context) -> PreviewNSView {
        PreviewNSView(session: session)
    }

    func updateNSView(_ view: PreviewNSView, context: Context) {
        view.aspect = aspect
    }

    final class PreviewNSView: NSView {
        private let previewLayer: AVCaptureVideoPreviewLayer

        init(session: AVCaptureSession) {
            previewLayer = AVCaptureVideoPreviewLayer(session: session)
            super.init(frame: .zero)
            wantsLayer = true
            layer = CALayer()
            layer?.backgroundColor = NSColor.black.cgColor
            previewLayer.videoGravity = .resizeAspect
            layer?.addSublayer(previewLayer)
        }

        var aspect: CGSize? {
            didSet { if aspect != oldValue { applyAspect() } }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyAspect()
        }

        /// Lock the window to the stream's aspect ratio and snap it there,
        /// keeping its width and top edge; free it when there is no stream.
        private func applyAspect() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            guard let aspect, aspect.width > 0, aspect.height > 0 else {
                window.resizeIncrements = NSSize(width: 1, height: 1)
                return
            }
            window.contentAspectRatio = aspect
            let content = window.contentRect(forFrameRect: window.frame)
            var size = NSSize(width: content.width, height: content.width * aspect.height / aspect.width)
            if let visible = window.screen?.visibleFrame {
                let maxContent = window.contentRect(forFrameRect: visible).size
                if size.height > maxContent.height {
                    size = NSSize(width: maxContent.height * aspect.width / aspect.height, height: maxContent.height)
                }
            }
            guard abs(size.height - content.height) > 0.5 || abs(size.width - content.width) > 0.5 else { return }
            let snapped = NSRect(x: content.minX, y: content.maxY - size.height, width: size.width, height: size.height)
            window.setFrame(window.frameRect(forContentRect: snapped), display: true, animate: true)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer.frame = bounds
            CATransaction.commit()
        }
    }
}
