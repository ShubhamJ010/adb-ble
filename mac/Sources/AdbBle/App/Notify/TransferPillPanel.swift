import AppKit
import SwiftUI

/// Floating, non-activating Liquid Glass pill for share transfers (ADR-008).
/// It parks under the menu bar item, grows while bytes move, and shrinks to a
/// compact result capsule. It is the only transfer UI; the popover stays closed.
final class TransferPillPanelController {
    private let panel: NSPanel
    private let pillModel: TransferPillModel
    private let hosting: TransferPillHostingView
    private let anchor: () -> NSRect?

    private let gap: CGFloat = 6
    /// Extra room for the entrance slide and glass edge.
    private let bleed: CGFloat = 14
    private var pendingHideWork: DispatchWorkItem?
    private var pendingPresentWork: DispatchWorkItem?

    init(anchor: @escaping () -> NSRect?) {
        self.anchor = anchor
        self.pillModel = TransferPillModel(isPresented: false)
        let canvas = Self.canvasSize
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: canvas.width, height: canvas.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.panel = panel

        self.hosting = TransferPillHostingView(rootView: TransferPillView(model: pillModel))
        panel.contentView = hosting
    }

    private static var canvasSize: CGSize {
        CGSize(
            width: TransferPillMetrics.longWidth + TransferPillMetrics.bleed * 2,
            height: TransferPillMetrics.height + TransferPillMetrics.bleed * 2
        )
    }

    func show(
        transfer: TransferState,
        topInset: CGFloat,
        onCancel: @escaping () -> Void,
        onAccept: @escaping () -> Void,
        onReject: @escaping () -> Void,
        onRetry: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        pendingHideWork?.cancel()
        pendingHideWork = nil
        pendingPresentWork?.cancel()
        pendingPresentWork = nil

        if panel.contentView !== hosting {
            panel.contentView = hosting
        }

        pillModel.onCancel = onCancel
        pillModel.onAccept = onAccept
        pillModel.onReject = onReject
        pillModel.onRetry = onRetry
        pillModel.onDismiss = onDismiss

        let wasVisible = panel.isVisible && pillModel.isPresented
        let visibleWidth = width(for: transfer)
        let target = targetFrame(visibleWidth: visibleWidth, topInset: topInset)

        if !wasVisible {
            pillModel.transfer = transfer
            pillModel.isPresented = false
            panel.alphaValue = 1
            panel.setFrame(target, display: true)
            panel.orderFrontRegardless()

            let present = DispatchWorkItem { [weak self] in
                self?.pillModel.isPresented = true
            }
            pendingPresentWork = present
            DispatchQueue.main.async(execute: present)
        } else {
            pillModel.transfer = transfer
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
        pillModel.transfer = nil
        pillModel.onCancel = {}
        pillModel.onAccept = {}
        pillModel.onReject = {}
        pillModel.onRetry = {}
        pillModel.onDismiss = {}
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }

    // MARK: - Placement

    private func width(for transfer: TransferState) -> CGFloat {
        TransferPillMetrics.width(for: transfer)
    }

    private func targetFrame(visibleWidth: CGFloat, topInset: CGFloat) -> NSRect {
        let canvas = Self.canvasSize
        let fallback = NSScreen.main?.visibleFrame ?? .zero
        guard let anchor = anchor() else {
            return NSRect(
                x: fallback.midX - canvas.width / 2,
                y: fallback.maxY - canvas.height - gap - topInset + bleed,
                width: canvas.width,
                height: canvas.height
            )
        }

        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? fallback

        let pillLeft = min(
            max(anchor.midX + 25 - visibleWidth / 2, visible.minX + 8),
            visible.maxX - visibleWidth - 8
        )
        let origin = NSPoint(
            x: pillLeft - (canvas.width - visibleWidth) / 2,
            y: min(
                max(anchor.minY - gap - topInset + bleed - canvas.height, visible.minY + 8),
                visible.maxY - canvas.height - 8
            )
        )
        return NSRect(origin: origin, size: canvas)
    }
}

/// A borderless panel swallows the first click unless the content view opts in.
private final class TransferPillHostingView: NSHostingView<TransferPillView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
