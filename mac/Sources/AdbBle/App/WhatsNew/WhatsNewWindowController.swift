import AppKit
import SwiftUI

final class WhatsNewPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// On-demand borderless release-notes panel. Built on show and freed on close,
/// like the Settings and setup windows.
final class WhatsNewWindowController: NSObject, NSWindowDelegate {
    private let release: WhatsNewRelease
    private let version: String
    private let onClosed: (WhatsNewWindowController) -> Void
    private var panel: WhatsNewPanel?

    init(
        release: WhatsNewRelease,
        version: String,
        onClosed: @escaping (WhatsNewWindowController) -> Void
    ) {
        self.release = release
        self.version = version
        self.onClosed = onClosed
        super.init()
    }

    var isVisible: Bool {
        panel?.isVisible == true
    }

    private var visibleFrame: NSRect {
        (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
    }

    func show() {
        if panel == nil {
            makePanel()
        }
        NSApp.activate(ignoringOtherApps: true)
        if let panel {
            let frame = visibleFrame
            if frame.width > 0, frame.height > 0 {
                panel.setFrameOrigin(NSPoint(
                    x: frame.midX - panel.frame.width / 2,
                    y: frame.midY - panel.frame.height / 2
                ))
            } else {
                panel.center()
            }
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func hide() {
        DispatchQueue.main.async { [weak self] in
            self?.panel?.close()
        }
    }

    private func makePanel() {
        let height = WhatsNewLayout.height(visibleHeight: visibleFrame.height)
        let size = NSSize(width: WhatsNewLayout.width, height: height)
        let panel = WhatsNewPanel(
            contentRect: NSRect(origin: .zero, size: size),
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
            self?.hide()
        }

        let hosting = NSHostingView(
            rootView: WhatsNewView(release: release, version: version, height: height) { [weak self] in
                self?.hide()
            }
        )
        hosting.sizingOptions = []
        panel.contentView = hosting
        self.panel = panel
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === panel else { return }
        closing.delegate = nil
        closing.contentView = nil
        panel = nil
        let callback = onClosed
        DispatchQueue.main.async {
            callback(self)
        }
    }
}
