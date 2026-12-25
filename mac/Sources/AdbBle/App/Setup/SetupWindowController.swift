import AppKit
import SwiftUI

/// Borderless floating setup panel. No title bar; the header drags the panel,
/// Esc closes it.
final class SetupPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// On-demand setup wizard window. Built on first present and released on close,
/// like `SettingsWindowController`: the hosting view tree is dropped when the
/// panel closes, so no wizard view exists at launch or after setup.
final class SetupWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let onClosed: (SetupWindowController) -> Void
    private var panel: SetupPanel?

    init(model: AppModel, onClosed: @escaping (SetupWindowController) -> Void) {
        self.model = model
        self.onClosed = onClosed
        super.init()
    }

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func show() {
        if panel == nil {
            makePanel()
        }
        NSApp.activate(ignoringOtherApps: true)
        panel?.center()
        panel?.makeKeyAndOrderFront(nil)
    }

    /// Coordinator finished or dismissed the wizard. `windowWillClose` runs the
    /// teardown, so this only asks AppKit to close the panel.
    func hide() {
        DispatchQueue.main.async { [weak self] in
            self?.panel?.close()
        }
    }

    private func makePanel() {
        let panel = SetupPanel(
            contentRect: NSRect(origin: .zero, size: SetupWizardLayout.size),
            styleMask: [.borderless, .nonactivatingPanel],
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
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .utilityWindow
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.delegate = self
        panel.onCancel = { [weak self] in
            guard let self else { return }
            let setup = self.model.setup
            guard !setup.activity.isWorking, !setup.isApplying else { return }
            setup.finish()
        }

        let hosting = NSHostingView(
            rootView: SetupWizardView(model: model) { [weak self] height in
                DispatchQueue.main.async {
                    self?.resize(to: height)
                }
            }
        )
        hosting.sizingOptions = []
        panel.contentView = hosting
        self.panel = panel
    }

    /// Fits the panel height to the current step and keeps the top edge in place.
    private func resize(to height: CGFloat) {
        guard let panel, height > 0 else { return }
        let target = max(SetupWizardLayout.minHeight, ceil(height))
        guard abs(panel.frame.height - target) > 0.5 else { return }
        var frame = panel.frame
        frame.origin.y += frame.height - target
        frame.size = NSSize(width: SetupWizardLayout.width, height: target)
        panel.setFrame(frame, display: true, animate: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === panel else { return }
        let setup = model.setup
        closing.delegate = nil
        closing.contentView = nil
        panel = nil
        setup.pauseScan()
        if setup.isPresented {
            setup.dismiss()
        }
        let callback = onClosed
        DispatchQueue.main.async {
            callback(self)
        }
    }
}

/// Header drag strip for the borderless panel.
struct SetupWindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView {
        DragView()
    }

    func updateNSView(_ nsView: DragView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}
