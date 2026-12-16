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

    private var pendingHideWork: DispatchWorkItem?
    private var pendingPresentWork: DispatchWorkItem?

    init(anchor: @escaping () -> NSRect?) {
        self.anchor = anchor
        self.pillModel = TransferPillModel(isPresented: false)
        let canvas = Self.canvasSize(height: TransferPillMetrics.height)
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

    private static func canvasSize(height: CGFloat) -> CGSize {
        CGSize(
            width: TransferPillMetrics.maxWidth + MenuBarPillPlacement.bleed * 2,
            height: height + MenuBarPillPlacement.bleed * 2
        )
    }

    /// Tall while the beam shows, capsule-height for every transfer phase.
    private var canvasSize: CGSize {
        Self.canvasSize(
            height: pillModel.dropHint != nil ? TransferPillMetrics.hintHeight : TransferPillMetrics.height
        )
    }

    /// True while a Finder drag owns the capsule, so a finished transfer's
    /// auto-dismiss never hides the drop target under the pointer.
    var isShowingDropHint: Bool { pillModel.dropHint != nil }

    /// Drag entered the icon: preview the share before the user lets go.
    func showDropHint(_ hint: TransferDropHint, centered: Bool, tint: Color) {
        pillModel.dropHint = hint
        pillModel.beamTint = tint
        present(visibleWidth: TransferPillMetrics.hintWidth, centered: centered)
    }

    /// Drag left or was cancelled. A live transfer keeps the capsule.
    func endDropHint() {
        guard pillModel.dropHint != nil else { return }
        pillModel.dropHint = nil
        if pillModel.transfer == nil {
            hide()
        }
    }

    func show(
        transfer: TransferState,
        centered: Bool,
        onCancel: @escaping () -> Void,
        onAccept: @escaping () -> Void,
        onReject: @escaping () -> Void,
        onRetry: @escaping () -> Void,
        onShowInFinder: @escaping () -> Void,
        onInstall: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        pillModel.onCancel = onCancel
        pillModel.onAccept = onAccept
        pillModel.onReject = onReject
        pillModel.onRetry = onRetry
        pillModel.onShowInFinder = onShowInFinder
        pillModel.onInstall = onInstall
        pillModel.onDismiss = onDismiss

        // The drop landed: the hint becomes the transfer in the same capsule.
        pillModel.dropHint = nil
        pillModel.transfer = transfer
        present(visibleWidth: TransferPillMetrics.width(for: transfer), centered: centered)
    }

    /// Places the canvas under the status item (or top-center during a call)
    /// and slides a hidden pill in, or retargets one that is already on screen.
    private func present(visibleWidth: CGFloat, centered: Bool) {
        pendingHideWork?.cancel()
        pendingHideWork = nil
        pendingPresentWork?.cancel()
        pendingPresentWork = nil

        // A torn-down panel comes back with no content view.
        if panel.contentView !== hosting {
            panel.contentView = hosting
        }

        let target = targetFrame(visibleWidth: visibleWidth, centered: centered)
        guard !(panel.isVisible && pillModel.isPresented) else {
            if panel.frame != target {
                panel.setFrame(target, display: false)
            }
            panel.orderFrontRegardless()
            return
        }

        pillModel.isPresented = false
        panel.alphaValue = 1
        panel.setFrame(target, display: true)
        panel.orderFrontRegardless()

        let work = DispatchWorkItem { [weak self] in
            self?.pillModel.isPresented = true
        }
        pendingPresentWork = work
        DispatchQueue.main.async(execute: work)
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
        pillModel.dropHint = nil
        pillModel.onCancel = {}
        pillModel.onAccept = {}
        pillModel.onReject = {}
        pillModel.onRetry = {}
        pillModel.onShowInFinder = {}
        pillModel.onInstall = {}
        pillModel.onDismiss = {}
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }

    // MARK: - Placement

    private func targetFrame(visibleWidth: CGFloat, centered: Bool) -> NSRect {
        if centered {
            return MenuBarPillPlacement.topCenter(anchor: anchor(), canvas: canvasSize)
        }
        return MenuBarPillPlacement.frame(
            anchor: anchor(),
            canvas: canvasSize,
            visibleWidth: visibleWidth
        )
    }
}

/// A borderless panel swallows the first click unless the content view opts in.
private final class TransferPillHostingView: NSHostingView<TransferPillView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
