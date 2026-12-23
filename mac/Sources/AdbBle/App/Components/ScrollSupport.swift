import SwiftUI

let PullThreshold: CGFloat = 170
let PullDeadZone: CGFloat = 16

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

/// Shared pull-to-refresh pill for the Notifications and Clipboard lists: the ring
/// fills with the pull, the arrow turns, and the pill becomes a spinner while
/// the list reloads. Both tabs use this one view so the gesture looks the same.
struct PullRefreshIndicator: View {
    let progress: CGFloat
    let isRefreshing: Bool

    private var isVisible: Bool { progress > 0 || isRefreshing }

    var body: some View {
        HStack(spacing: 6) {
            if isRefreshing {
                ProgressView()
                    .controlSize(.mini)
                Text("Refreshing…")
                    .contentTransition(.opacity)
            } else {
                ZStack {
                    Circle()
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1.4)
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(
                            Color.primary.opacity(0.55),
                            style: StrokeStyle(lineWidth: 1.4, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                    Image(systemName: "arrow.down")
                        .font(.system(size: 7, weight: .bold))
                        .rotationEffect(.degrees(Double(progress) * 180))
                }
                .frame(width: 14, height: 14)
                Text(progress >= 1 ? "Release to refresh" : "Pull to refresh")
                    .contentTransition(.opacity)
            }
        }
        .font(.system(size: 9, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .opacity(isVisible ? 1 : 0)
        .scaleEffect(isVisible ? 1 : 0.9, anchor: .top)
        .offset(y: 4 + progress * 10)
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.12), value: progress)
        .animation(.spring(response: 0.26, dampingFraction: 0.9), value: isVisible)
        .animation(.easeInOut(duration: 0.2), value: isRefreshing)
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
    /// True only when the active gesture started while the list was already at the top.
    var canPullFromTop = true

    /// 0 at rest, 1 once the pull is far enough to refresh.
    var pullProgress: CGFloat {
        let effective = max(0, -accumulator - PullDeadZone)
        return min(1, effective / max(1, PullThreshold - PullDeadZone))
    }

    func reset() {
        resetWork?.cancel()
        resetWork = nil
        accumulator = 0
        armed = false
    }
}
