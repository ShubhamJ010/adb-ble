import AppKit
import SwiftUI

/// Exact-equality on modifier flags is fragile (Caps Lock bit breaks it):
/// classify by relevant bits only, ignoring caps/numericPad/function.
private extension NSEvent.ModifierFlags {
    var isOnlyCommand: Bool {
        contains(.command) && !contains(.control) && !contains(.option) && !contains(.shift)
    }

    var isOnlyOption: Bool {
        contains(.option) && !contains(.command) && !contains(.control) && !contains(.shift)
    }

    var isPlain: Bool {
        !contains(.command) && !contains(.control) && !contains(.option) && !contains(.shift)
    }
}

/// The mirror window: one fixed-size borderless glass panel. No chrome —
/// Esc/⌘W closes it, and the mirror auto-starts on open.
final class MirrorPanelController: NSObject {
    private static let size = NSSize(width: 300, height: 540)

    private let panel: MirrorPanel
    private let session: MirrorSession
    /// Local scroll monitor: every trackpad scroll over the panel becomes a
    /// phone scroll. Installed while shown, removed on hide/quit.
    private var scrollMonitor: Any?
    /// Local mouse monitor: click/drag over the video becomes a phone
    /// finger down/move/up on the same control channel.
    private var mouseMonitor: Any?
    /// Current drag position (nil = no drag in progress).
    private var dragUnitPoint: CGPoint?
    /// Local key monitor: the Mac keyboard types into the phone.
    private var keyMonitor: Any?

    init(session: MirrorSession) {
        self.session = session

        // Activating panel on purpose: a nonactivating panel never activates
        // AdbBle on click, so keys land on the frontmost app beneath.
        let panel = MirrorPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless],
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
        installScrollMonitor()
        installMouseMonitor()
        installKeyMonitor()
        Task { [weak self] in await self?.fitToDevice() }
    }

    // MARK: - Trackpad input

    /// A local monitor catches scroll events regardless of which SwiftUI
    /// view is under the pointer (the video view never hit-tests), and
    /// consuming the event keeps the panel from scrolling anything itself.
    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            self.handleScroll(event)
            return nil
        }
    }

    private func installMouseMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            self.handleMouse(event)
            // Not consumed: AppKit still makes the panel key on click, and
            // the video area has no other mouse targets.
            return event
        }
    }

    /// Click = finger down+up (tap). Click, hold, move = one finger drag.
    /// Events outside the video (the glass strip) pass through, so window
    /// dragging keeps working.
    private func handleMouse(_ event: NSEvent) -> Bool {
        guard session.phase == .live, let view = panel.contentView else { return false }
        let point = view.convert(event.locationInWindow, from: nil)
        let rect = videoRect(in: view)
        switch event.type {
        case .leftMouseDown:
            guard let unit = unitPoint(for: point, in: rect) else { return false }
            dragUnitPoint = unit
            session.handleDragBegan(atUnitPoint: unit)
            return true
        case .leftMouseDragged:
            guard dragUnitPoint != nil else { return false }
            let clamped = clampedPoint(point, to: rect)
            let unit = unitPoint(for: clamped, in: rect) ?? CGPoint(x: 0.5, y: 0.5)
            dragUnitPoint = unit
            session.handleDragMoved(atUnitPoint: unit)
            return true
        case .leftMouseUp:
            guard let unit = dragUnitPoint else { return false }
            dragUnitPoint = nil
            session.handleDragEnded(atUnitPoint: unit)
            return true
        default:
            return false
        }
    }

    /// System keys handled here (both edges consumed, no HID leak):
    /// Esc = Android Back (hide when not live), ⌘Esc = quit session,
    /// ⌘W = phone Home, ⌥↑/⌥↓ = notification shade/collapse.
    /// ⌘R stays local via hosting performKeyEquivalent (down only;
    /// its up is swallowed here). Everything else → UHID HID reports.
    /// Modifier-only changes arrive as flagsChanged (never keyDown).
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            // ⌘Esc first, any AdbBle window: while mirror visible it quits the
            // session. No menu equivalent exists for ⌘Esc, so nothing to beat.
            if event.type != .flagsChanged {
                let preFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if preFlags.isOnlyCommand, event.keyCode == 53, self.panel.isVisible {
                    if event.type == .keyDown { self.hide() }
                    return nil
                }
            }
            guard event.window === self.panel else { return event }
            if event.type == .flagsChanged {
                self.session.handleModifierFlags(event.modifierFlags)
                return nil
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isDown = event.type == .keyDown
            if flags.isPlain, event.keyCode == 53 { // Esc -> Android Back
                if self.session.phase == .live {
                    self.session.pressBack(isDown: isDown)
                } else if isDown {
                    self.hide()
                }
                return nil
            }
            if flags.isOnlyCommand, event.keyCode == 13 { // ⌘W -> phone Home
                self.session.pressHome(isDown: isDown)
                return nil
            }
            if flags.isOnlyCommand, event.keyCode == 15 { // ⌘R restart (hosting)
                return isDown ? event : nil
            }
            if flags.isOnlyOption, event.keyCode == 0x7E { // ⌥↑ shade
                if isDown { self.session.expandNotifications() }
                return nil
            }
            if flags.isOnlyOption, event.keyCode == 0x7D { // ⌥↓ collapse
                if isDown { self.session.collapsePanels() }
                return nil
            }
            if event.type == .keyDown || event.type == .keyUp {
                self.session.handleKey(
                    isDown: event.type == .keyDown,
                    macKeyCode: event.keyCode,
                    modifiers: event.modifierFlags,
                    isRepeat: event.isARepeat
                )
            }
            return nil
        }
    }

    private func removeInputMonitors() {
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
        }
        scrollMonitor = nil
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
        }
        mouseMonitor = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
        dragUnitPoint = nil
    }

    private func handleScroll(_ event: NSEvent) {
        guard session.phase == .live else { return }
        // Inertia after lift would keep dragging with no finger; the phone
        // gets the real gesture only.
        guard event.momentumPhase == [] else { return }
        let phase = event.phase
        guard phase != .mayBegin else { return }
        let gesture: MirrorSession.TrackpadGesture
        if !event.hasPreciseScrollingDeltas || phase == [] {
            // Classic wheel (or a device without gesture phases): wheel scroll.
            gesture = .wheel
        } else if phase.contains(.began) {
            gesture = .began
        } else if phase.contains(.ended) || phase.contains(.cancelled) {
            gesture = .ended
        } else {
            gesture = .changed
        }
        session.handleTrackpadGesture(
            gesture,
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            inverted: event.isDirectionInvertedFromDevice,
            precise: event.hasPreciseScrollingDeltas,
            unitPoint: videoUnitPoint(for: event)
        )
    }

    /// The aspect-fitted video inside the 8pt glass padding. Uses the
    /// device aspect (same as the stream's), so no layout plumbing is needed.
    private func videoRect(in view: NSView) -> NSRect {
        let inner = view.bounds.insetBy(dx: 8, dy: 8)
        guard inner.width > 0, inner.height > 0 else { return inner }
        guard let device = session.deviceSize, device.width > 0, device.height > 0 else { return inner }
        let aspect = CGFloat(device.width) / CGFloat(device.height)
        if inner.width / inner.height > aspect {
            let width = inner.height * aspect
            return NSRect(x: inner.midX - width / 2, y: inner.minY, width: width, height: inner.height)
        }
        let height = inner.width / aspect
        return NSRect(x: inner.minX, y: inner.midY - height / 2, width: inner.width, height: height)
    }

    /// Normalized video pixel position (0...1, top-left origin) for a view
    /// point, nil when the point is outside the video.
    private func unitPoint(for point: NSPoint, in rect: NSRect) -> CGPoint? {
        guard rect.width > 0, rect.height > 0, rect.contains(point) else { return nil }
        let x = (point.x - rect.minX) / rect.width
        // The video layer's origin is bottom-left in this view, which is
        // already the phone's top-left after the aspect fit (verified on
        // device: a half-flip put taps on the opposite half).
        let y = (point.y - rect.minY) / rect.height
        return CGPoint(x: x, y: y)
    }

    private func clampedPoint(_ point: NSPoint, to rect: NSRect) -> NSPoint {
        NSPoint(
            x: min(max(point.x, rect.minX), rect.maxX),
            y: min(max(point.y, rect.minY), rect.maxY)
        )
    }

    /// Pointer position inside the video for a scroll event; a pointer in
    /// the glass padding scrolls from the middle.
    private func videoUnitPoint(for event: NSEvent) -> CGPoint {
        let center = CGPoint(x: 0.5, y: 0.5)
        guard let view = panel.contentView else { return center }
        let point = view.convert(event.locationInWindow, from: nil)
        return unitPoint(for: point, in: videoRect(in: view)) ?? center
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
        removeInputMonitors()
        panel.orderOut(nil)
        session.stop()
    }

    /// App quit: stop the mirror first, then hide (no second stop).
    func shutdown() {
        removeInputMonitors()
        session.stop()
        panel.orderOut(nil)
    }
}

extension MirrorPanelController: NSWindowDelegate {
    /// Any close path must still stop scrcpy + monitors.
    func windowWillClose(_ notification: Notification) {
        removeInputMonitors()
        session.stop()
    }
}

/// Borderless panel that can become key.
final class MirrorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Hosts the SwiftUI content and owns the AppKit seam SwiftUI cannot give
/// us: the ⌘R key equivalent (Esc/⌘W/⌘Esc live in the panel key monitor).
final class MirrorHostingView: NSHostingView<MirrorWindowView> {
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
        if flags.isOnlyCommand, event.keyCode == 15 { // ⌘R
            onRestart?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
