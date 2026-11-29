import AppKit
import SwiftUI

/// Tracks the enclosing `NSScrollView`'s top and bottom remaining scroll distance.
struct ScrollEdgeFadeState: Equatable {
    var topFade: CGFloat = 0
    var bottomFade: CGFloat = 0
}

/// Softens the top and bottom edges of a scroll view with a feathered fade
/// and subtle edge blur, driven by `ScrollEdgeFadeState`.
struct ScrollEdgeFadeModifier: ViewModifier {
    let state: ScrollEdgeFadeState
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if state.topFade > 0.5 {
                    EdgeBlurStrip(height: state.topFade, edge: .top)
                }
            }
            .overlay(alignment: .bottom) {
                if state.bottomFade > 0.5 {
                    EdgeBlurStrip(height: state.bottomFade, edge: .bottom)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .compositingGroup()
            .mask {
                VStack(spacing: 0) {
                    if state.topFade > 0.5 {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: .black.opacity(0.22), location: 0.35),
                                .init(color: .black.opacity(0.65), location: 0.68),
                                .init(color: .black, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: state.topFade)
                    }

                    Color.black

                    if state.bottomFade > 0.5 {
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0.0),
                                .init(color: .black.opacity(0.65), location: 0.32),
                                .init(color: .black.opacity(0.22), location: 0.65),
                                .init(color: .clear, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: state.bottomFade)
                    }
                }
            }
    }
}

private struct EdgeBlurStrip: View {
    enum Edge { case top, bottom }
    let height: CGFloat
    let edge: Edge

    var body: some View {
        VisualEffectBlurStrip(height: height, edge: edge)
            .frame(height: height)
            .allowsHitTesting(false)
    }
}

private struct VisualEffectBlurStrip: NSViewRepresentable {
    let height: CGFloat
    let edge: EdgeBlurStrip.Edge

    func makeNSView(context: Context) -> PassthroughBlurView {
        let view = PassthroughBlurView()
        view.material = .popover
        view.blendingMode = .withinWindow
        view.state = .active
        view.maskImage = maskImage(height: height, edge: edge)
        return view
    }

    func updateNSView(_ nsView: PassthroughBlurView, context: Context) {
        nsView.maskImage = maskImage(height: height, edge: edge)
    }

    private func maskImage(height: CGFloat, edge: EdgeBlurStrip.Edge) -> NSImage {
        let h = max(8, Int(ceil(height)))
        let image = NSImage(size: NSSize(width: 8, height: h), flipped: false) { rect in
            let colors = edge == .top
                ? [NSColor.clear, NSColor.black.withAlphaComponent(0.5), NSColor.black]
                : [NSColor.black, NSColor.black.withAlphaComponent(0.5), NSColor.clear]
            let locations: [CGFloat] = [0.0, 0.5, 1.0]
            if let gradient = NSGradient(colors: colors, atLocations: locations, colorSpace: .deviceRGB) {
                gradient.draw(in: rect, angle: 90)
            }
            return true
        }
        image.resizingMode = .stretch
        return image
    }
}

private final class PassthroughBlurView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct ScrollOffsetObserver: NSViewRepresentable {
    var maxFade: CGFloat = 26
    let onChange: (ScrollEdgeFadeState) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(maxFade: maxFade, onChange: onChange)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        let coordinator = context.coordinator
        DispatchQueue.main.async { coordinator.attach(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.maxFade = maxFade
        coordinator.onChange = onChange
        DispatchQueue.main.async { coordinator.attach(from: nsView) }
    }

    final class Coordinator: NSObject {
        var maxFade: CGFloat
        var onChange: (ScrollEdgeFadeState) -> Void
        private weak var scrollView: NSScrollView?
        private var observers: [NSObjectProtocol] = []

        init(maxFade: CGFloat, onChange: @escaping (ScrollEdgeFadeState) -> Void) {
            self.maxFade = maxFade
            self.onChange = onChange
        }

        deinit { detach() }

        func attach(from anchor: NSView) {
            guard let scroll = anchor.enclosingScrollView else { return }
            if scrollView !== scroll {
                detach()
                scrollView = scroll
                setup(on: scroll)
            }
            publish()
        }

        private func detach() {
            for token in observers {
                NotificationCenter.default.removeObserver(token)
            }
            observers.removeAll()
            scrollView = nil
        }

        private func setup(on scroll: NSScrollView) {
            let clip = scroll.contentView
            clip.postsBoundsChangedNotifications = true
            scroll.postsFrameChangedNotifications = true

            observers.append(
                NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: clip,
                    queue: .main
                ) { [weak self] _ in
                    self?.publish()
                }
            )
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification,
                    object: scroll,
                    queue: .main
                ) { [weak self] _ in
                    self?.publish()
                }
            )
            if let doc = scroll.documentView {
                doc.postsFrameChangedNotifications = true
                observers.append(
                    NotificationCenter.default.addObserver(
                        forName: NSView.frameDidChangeNotification,
                        object: doc,
                        queue: .main
                    ) { [weak self] _ in
                        self?.publish()
                    }
                )
            }
        }

        private func publish() {
            guard let scroll = scrollView, let doc = scroll.documentView else {
                onChange(ScrollEdgeFadeState())
                return
            }
            let clip = scroll.contentView.bounds
            let docHeight = doc.frame.height
            let topDist: CGFloat
            let bottomDist: CGFloat
            if doc.isFlipped {
                topDist = max(0, clip.origin.y)
                bottomDist = max(0, docHeight - clip.maxY)
            } else {
                topDist = max(0, docHeight - clip.maxY)
                bottomDist = max(0, clip.origin.y)
            }
            let next = ScrollEdgeFadeState(
                topFade: topDist > 0.5 ? min(maxFade, topDist * 3.0) : 0,
                bottomFade: bottomDist > 0.5 ? min(maxFade, bottomDist * 3.0) : 0
            )
            DispatchQueue.main.async { [onChange] in
                onChange(next)
            }
        }
    }
}

extension View {
    func scrollEdgeFade(_ state: ScrollEdgeFadeState, cornerRadius: CGFloat = 12) -> some View {
        modifier(ScrollEdgeFadeModifier(state: state, cornerRadius: cornerRadius))
    }
}
