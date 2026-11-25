import SwiftUI

let PullThreshold: CGFloat = 170

struct ScrollViewLocator: NSViewRepresentable {
    let onResolve: (NSScrollView?) -> Void

    final class Coordinator {
        var resolved: NSScrollView?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        let coordinator = context.coordinator
        DispatchQueue.main.async { resolve(view, coordinator: coordinator) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        DispatchQueue.main.async { resolve(nsView, coordinator: coordinator) }
    }

    /// Publishes only when the enclosing scroll view actually changes, so a
    /// body refresh can't bounce back through @State forever.
    private func resolve(_ view: NSView, coordinator: Coordinator) {
        let scroll = view.enclosingScrollView
        guard coordinator.resolved !== scroll else { return }
        coordinator.resolved = scroll
        onResolve(scroll)
    }
}

@Observable
final class SwipeRefreshGate {
    var monitor: Any?
    var accumulator: CGFloat = 0
    var lastEvent = Date.distantPast
    var lastFire = Date.distantPast
    var resetWork: DispatchWorkItem?
    /// True once the pull is far enough that releasing should refresh.
    var armed = false

    /// 0 at rest, 1 once the pull is far enough to refresh.
    var pullProgress: CGFloat {
        min(1, max(0, -accumulator / PullThreshold))
    }

    func reset() {
        resetWork?.cancel()
        resetWork = nil
        accumulator = 0
        armed = false
    }
}
