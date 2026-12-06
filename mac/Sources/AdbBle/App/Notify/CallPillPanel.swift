import AppKit
import SwiftUI

/// Floating, non-activating Liquid Glass pill that replaces the macOS call
/// banner. It parks under the menu bar item and follows one call through
/// ringing → answered → ended. It is the only call UI: clicking the menu bar
/// item during a call surfaces this panel instead of opening the popover.
final class CallPillPanelController {
    private let panel: NSPanel
    private let pillModel: CallPillModel
    private let hosting: CallPillHostingView
    private let anchor: () -> NSRect?

    private let gap: CGFloat = 6
    /// Extra vertical/horizontal room for the entrance slide & hover glow.
    private let bleed: CGFloat = 14
    private var pendingHideWork: DispatchWorkItem?
    private var pendingPresentWork: DispatchWorkItem?

    init(
        anchor: @escaping () -> NSRect?,
        onSwipe: @escaping () -> Void
    ) {
        self.anchor = anchor

        let initialCall = PhoneCallState(
            state: "ended", name: "", number: nil, contactHash: nil, notifKey: nil)
        let pillModel = CallPillModel(call: initialCall, isPresented: false)
        self.pillModel = pillModel

        let canvas = CallPillView.size(isRinging: true)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: canvas.width + bleed * 2, height: canvas.height + bleed * 2),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // A window shadow on a transparent panel can fall back to a rectangle;
        // the pill's own glass edge is the only chrome it needs.
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.panel = panel

        self.hosting = CallPillHostingView(rootView: CallPillView(model: pillModel))
        hosting.onSwipe = onSwipe
        panel.contentView = hosting
    }

    func show(
        call: PhoneCallState,
        onAccept: @escaping () -> Void,
        onDecline: @escaping () -> Void,
        loadAvatar: @escaping (String) async -> NSImage?
    ) {
        pendingHideWork?.cancel()
        pendingHideWork = nil
        pendingPresentWork?.cancel()
        pendingPresentWork = nil

        if panel.contentView !== hosting {
            panel.contentView = hosting
        }

        let wasVisible = panel.isVisible && pillModel.isPresented
        pillModel.loadAvatar = loadAvatar
        pillModel.onAccept = onAccept
        pillModel.onDecline = onDecline

        // Keep the transparent canvas sized to the ringing pill throughout the
        // call so morphing never clips, while clamping to the visible pill width
        // so the small active pill stays centered under the menu bar icon.
        let canvas = CallPillView.size(isRinging: true)
        let visible = CallPillView.size(isRinging: call.state == "ringing")
        let target = targetFrame(
            for: CGSize(width: canvas.width + bleed * 2, height: canvas.height + bleed * 2),
            visibleWidth: visible.width
        )

        if !wasVisible {
            pillModel.isPresented = false
            pillModel.call = call
            panel.alphaValue = 1
            panel.setFrame(target, display: true)
            panel.orderFrontRegardless()

            let present = DispatchWorkItem { [weak self] in
                self?.pillModel.isPresented = true
            }
            pendingPresentWork = present
            DispatchQueue.main.async(execute: present)
        } else {
            pillModel.call = call
            if panel.frame != target {
                panel.setFrame(target, display: false)
            }
            panel.orderFrontRegardless()
        }
    }

    func hide(completion: (() -> Void)? = nil) {
        pendingPresentWork?.cancel()
        pendingPresentWork = nil
        pendingHideWork?.cancel()
        pendingHideWork = nil

        guard panel.isVisible else {
            tearDown()
            completion?()
            return
        }

        pillModel.isPresented = false
        let work = DispatchWorkItem { [weak self] in
            self?.tearDown()
            completion?()
        }
        pendingHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
    }

    private func tearDown() {
        pendingPresentWork?.cancel()
        pendingPresentWork = nil
        pendingHideWork?.cancel()
        pendingHideWork = nil
        pillModel.loadAvatar = nil
        pillModel.onAccept = {}
        pillModel.onDecline = {}
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }

    // MARK: - Placement

    private func targetFrame(for size: CGSize, visibleWidth: CGFloat) -> NSRect {
        let fallback = NSScreen.main?.visibleFrame ?? .zero
        guard let anchor = anchor() else {
            return NSRect(
                x: fallback.midX - size.width / 2,
                y: fallback.maxY - size.height - gap + bleed,
                width: size.width,
                height: size.height
            )
        }

        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? fallback

        let pillLeft = min(
            max(anchor.midX + 25 - visibleWidth / 2, visible.minX + 8),
            visible.maxX - visibleWidth - 8
        )
        let origin = NSPoint(
            x: pillLeft - (size.width - visibleWidth) / 2,
            y: min(
                max(anchor.minY - gap + bleed - size.height, visible.minY + 8),
                visible.maxY - size.height - 8)
        )
        return NSRect(origin: origin, size: size)
    }
}

/// A borderless panel swallows the first click unless the content view opts in.
/// It also turns either direction of a two-finger trackpad swipe into dismiss.
private final class CallPillHostingView: NSHostingView<CallPillView> {
    var onSwipe: (() -> Void)?

    private var swipeX: CGFloat = 0
    private let swipeThreshold: CGFloat = 60

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas, event.momentumPhase == [] else {
            super.scrollWheel(with: event)
            return
        }
        switch event.phase {
        case .began:
            swipeX = 0
        case .changed:
            let dx = event.scrollingDeltaX
            if abs(dx) > abs(event.scrollingDeltaY) { swipeX += dx }
        case .ended, .cancelled:
            if abs(swipeX) >= swipeThreshold {
                onSwipe?()
            }
            swipeX = 0
        default:
            break
        }
    }
}
