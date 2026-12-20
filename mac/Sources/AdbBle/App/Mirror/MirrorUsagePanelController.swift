import AppKit
import SwiftUI

/// Centered transparent first-run usage sheet over the mirror.
/// Dismiss (Got it / Esc) sets the seen flag; hiding the mirror
/// without dismissing leaves the flag unset.
final class MirrorUsagePanelController: NSObject {
    private let panel: MirrorPanel
    private let gate: MirrorUsageGate
    private var escMonitor: Any?
    var onDismiss: (() -> Void)?

    var isVisible: Bool { panel.isVisible }

    init(model: AppModel) {
        let panel = MirrorPanel(
            contentRect: NSRect(origin: .zero, size: MirrorUsageView.sheetSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.panel = panel
        self.gate = MirrorUsageGate(defaults: model.defaults)
        super.init()
        panel.delegate = self
        let hosting = NSHostingView(rootView: MirrorUsageView(model: model, onDismiss: { [weak self] in
            self?.dismiss()
        }))
        hosting.sizingOptions = []
        panel.contentView = hosting
    }

    func showIfFirstRun(on screen: NSScreen?) {
        guard !gate.hasSeen else { return }
        show(on: screen)
    }

    func show(on screen: NSScreen?) {
        guard !panel.isVisible else { return }
        let screen = screen ?? NSScreen.main
        if let screen {
            panel.setFrameOrigin(Self.centeredOrigin(size: MirrorUsageView.sheetSize, visibleFrame: screen.visibleFrame))
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
        installEscMonitor()
    }

    /// Got it / Esc path: mark seen, close, refocus the mirror.
    func dismiss() {
        gate.markSeen()
        hide()
        onDismiss?()
    }

    /// Mirror hiding path: close without marking seen.
    func hide() {
        removeEscMonitor()
        panel.orderOut(nil)
    }

    static func centeredOrigin(size: NSSize, visibleFrame: NSRect) -> NSPoint {
        func clampedOrigin(center: CGFloat, length: CGFloat, lo: CGFloat, hi: CGFloat) -> CGFloat {
            guard length <= hi - lo else { return lo }
            return min(max(center - length / 2, lo), hi - length)
        }
        return NSPoint(
            x: clampedOrigin(
                center: visibleFrame.midX, length: size.width,
                lo: visibleFrame.minX, hi: visibleFrame.maxX),
            y: clampedOrigin(
                center: visibleFrame.midY, length: size.height,
                lo: visibleFrame.minY, hi: visibleFrame.maxY)
        )
    }

    private func installEscMonitor() {
        guard escMonitor == nil else { return }
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel, event.keyCode == 53 else { return event }
            self.dismiss()
            return nil
        }
    }

    private func removeEscMonitor() {
        if let escMonitor {
            NSEvent.removeMonitor(escMonitor)
            self.escMonitor = nil
        }
    }
}

extension MirrorUsagePanelController: NSWindowDelegate {
    /// Window close while sheet is key: treat as dismiss, mirror refocuses.
    func windowWillClose(_ notification: Notification) {
        gate.markSeen()
        removeEscMonitor()
        onDismiss?()
    }
}
