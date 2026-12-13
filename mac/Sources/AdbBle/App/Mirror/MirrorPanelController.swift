import AppKit
import SwiftUI

/// The mirror window: one fixed-size borderless glass panel. No chrome —
/// Esc/⌘W closes it, and the mirror auto-starts on open.
final class MirrorPanelController: NSObject {
    private static let size = NSSize(width: 300, height: 540)

    private let panel: MirrorPanel
    private let session: MirrorSession

    init(session: MirrorSession) {
        self.session = session

        let panel = MirrorPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        // Always on top of normal windows (default behaviour, no toggle).
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Window shadow follows the backing-store alpha, which the view
        // clips to the rounded shape.
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        // Manual drag lives in MirrorHostingView (mouseDown/mouseDragged);
        // AppKit background-drag left off so the two can't fight.
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        // Fixed size, hard-locked: AppKit cannot stretch the panel to the
        // hosting view's flexible fitting size.
        panel.minSize = Self.size
        panel.maxSize = Self.size
        self.panel = panel
        super.init()
        panel.delegate = self

        let hosting = MirrorHostingView(rootView: MirrorWindowView(session: session))
        hosting.sizingOptions = []
        hosting.onEscape = { [weak self] in self?.hide() }
        hosting.onRestart = { [weak self] in self?.session.restart() }
        panel.contentView = hosting

        if let visible = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(
                x: visible.midX - Self.size.width / 2,
                y: visible.midY - Self.size.height / 2
            ))
        }
    }

    func show() {
        session.startWhenReady = true
        session.prepareIfNeeded()
        if session.phase == .idle {
            session.start()
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
        Task { [weak self] in await self?.fitToDevice() }
    }

    /// Size the panel so the video area inside the 8pt glass padding
    /// exactly matches the device aspect: no letterbox bars, glass frame
    /// intact.
    private func fitToDevice() async {
        await session.refreshDeviceSize()
        guard let device = session.deviceSize, device.width > 0, device.height > 0 else { return }
        let height = Self.size.height
        let padding: CGFloat = 8
        let innerWidth = ((height - 2 * padding) * CGFloat(device.width) / CGFloat(device.height)).rounded()
        let width = innerWidth + 2 * padding
        let newSize = NSSize(width: width, height: height)
        guard panel.frame.size != newSize else { return }
        panel.minSize = newSize
        panel.maxSize = newSize
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        var origin = NSPoint(x: center.x - width / 2, y: center.y - height / 2)
        if let visible = NSScreen.main?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX), visible.maxX - width)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - height)
        }
        panel.setFrame(NSRect(origin: origin, size: newSize), display: true)
    }

    func hide() {
        panel.orderOut(nil)
        session.stop()
    }

    /// App quit: stop the mirror first, then hide (no second stop).
    func shutdown() {
        session.stop()
        panel.orderOut(nil)
    }
}

extension MirrorPanelController: NSWindowDelegate {
    /// Esc/⌘W hide the panel; any other close path must still stop scrcpy.
    func windowWillClose(_ notification: Notification) {
        session.stop()
    }
}

/// A borderless panel that can become key without activating the app.
final class MirrorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Hosts the SwiftUI content and owns the AppKit seam SwiftUI cannot give
/// us: Esc/⌘W/⌘R key equivalents.
final class MirrorHostingView: NSHostingView<MirrorWindowView> {
    var onEscape: (() -> Void)?
    var onRestart: (() -> Void)?

    required init(rootView: MirrorWindowView) {
        super.init(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("MirrorHostingView is created in code only")
    }

    override var acceptsFirstResponder: Bool { true }

    // Drag by the frame only, manual tracking: `mouseDownCanMoveWindow` was
    // ignored through the SwiftUI hosting view (verified: frame grab did
    // nothing), so mouse-down records the grab and mouse-dragged moves the
    // panel by the same delta. The grab zone is the outer strip only —
    // `hitTest` claims just that strip for self and passes the interior to
    // SwiftUI subviews, so future phone input (tap/swipe over the video)
    // reaches its views instead of moving the window. A future control
    // placed in the strip needs its own hit-test exception.
    private var dragStart: NSPoint?
    private var windowStartOrigin: NSPoint?

    private func isFrameStrip(_ point: NSPoint) -> Bool {
        point.x < 12 || point.y < 12 || point.x > bounds.width - 12 || point.y > bounds.height - 12
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isFrameStrip(point) ? self : super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        guard isFrameStrip(event.locationInWindow) else {
            dragStart = nil
            windowStartOrigin = nil
            return
        }
        dragStart = NSEvent.mouseLocation
        windowStartOrigin = window?.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart, let windowStartOrigin, let window else { return }
        let current = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(
            x: windowStartOrigin.x + current.x - dragStart.x,
            y: windowStartOrigin.y + current.y - dragStart.y
        ))
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
        windowStartOrigin = nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.isEmpty, event.charactersIgnoringModifiers == "\u{1b}" {
            onEscape?()
            return true
        }
        if flags == .command, event.keyCode == 13 { // ⌘W
            onEscape?()
            return true
        }
        if flags == .command, event.keyCode == 15 { // ⌘R
            onRestart?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
