import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI

struct MirrorVideoView: NSViewRepresentable {
    let buffer: CVPixelBuffer
    let roundCorners: Bool
    let isPaused: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = MirrorVideoPassthroughView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspectFill
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.cornerRadius = roundCorners ? 14 : 0
        view.layer?.masksToBounds = true
        context.coordinator.layer = view.layer
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let targetRadius: CGFloat = roundCorners ? 14 : 0
        if nsView.layer?.cornerRadius != targetRadius {
            nsView.layer?.cornerRadius = targetRadius
        }
        context.coordinator.layer = nsView.layer
        context.coordinator.setPaused(isPaused)
        if !isPaused {
            context.coordinator.enqueue(buffer)
        }
    }

    final class Coordinator: @unchecked Sendable {
        static let ciContext = CIContext()
        let renderQueue = DispatchQueue(label: "adbble.mirror-render", qos: .userInteractive)
        let lock = NSLock()
        var pendingBuffer: CVPixelBuffer?
        var isRendering = false
        var isPaused = false
        @MainActor weak var layer: CALayer?

        /// Drop pending and future frames while pocketed or under a static
        /// sleep/lock overlay: no CIContext conversion or new CGImage.
        func setPaused(_ paused: Bool) {
            lock.lock()
            isPaused = paused
            if paused {
                pendingBuffer = nil
            }
            lock.unlock()
        }

        func enqueue(_ buffer: CVPixelBuffer) {
            lock.lock()
            if isPaused {
                pendingBuffer = nil
                lock.unlock()
                return
            }
            pendingBuffer = buffer
            let shouldStart = !isRendering
            if shouldStart {
                isRendering = true
            }
            lock.unlock()
            guard shouldStart else { return }
            renderQueue.async { [weak self] in
                self?.drainNext()
            }
        }

        func drainNext() {
            while true {
                lock.lock()
                if isPaused {
                    pendingBuffer = nil
                    isRendering = false
                    lock.unlock()
                    return
                }
                let next = pendingBuffer
                pendingBuffer = nil
                guard let buffer = next else {
                    isRendering = false
                    lock.unlock()
                    return
                }
                lock.unlock()

                let image = CIImage(cvPixelBuffer: buffer)
                guard let cgImage = Self.ciContext.createCGImage(image, from: image.extent) else {
                    continue
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, let layer = self.layer else { return }
                    self.lock.lock()
                    let paused = self.isPaused
                    self.lock.unlock()
                    guard !paused else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer.contents = cgImage
                    CATransaction.commit()
                }
            }
        }
    }
}
