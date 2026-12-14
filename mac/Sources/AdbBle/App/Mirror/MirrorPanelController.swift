import AppKit
import Carbon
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
    private let model: AppModel
    private weak var hosting: MirrorHostingView?
    /// App that was frontmost before hover-focus activated the mirror, restored on exit.
    private var previousApp: NSRunningApplication?
    private var hoverWork: DispatchWorkItem?
    private var isHovering = false
    private var hasUserMoved = false
    private var isObservingSession = false
    private var isObservingVideoSize = false
    /// Last orientation the panel was fitted to; resize only on a flip, so
    /// mid-orientation size jitter (split-screen, fold) cannot thrash it.
    private var lastLandscape: Bool?
    /// Pending rotation resize, fired after the blur-in ramps up.
    private var rotateResizeTask: Task<Void, Never>?
    /// Monotonic counter so an older resize completion cannot clear a newer flip.
    private var rotateGeneration = 0
    private var resignObserver: NSObjectProtocol?
    var onReadyToShow: (() -> Void)?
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
    /// System-wide ⌘Esc hotkey, registered only while the panel shows:
    /// a local monitor never fires while another app is frontmost, and
    /// watching a video means the mouse (and focus) is usually elsewhere.
    private var quitHotKey: EventHotKeyRef?
    private var quitHotKeyHandler: EventHandlerRef?

    init(session: MirrorSession, model: AppModel) {
        self.session = session
        self.model = model

        // Activating panel on purpose: a nonactivating panel never activates
        // AdbBle on click, so keys land on the frontmost app beneath.
        let panel = MirrorPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = model.isMirrorAlwaysOnTop ? .floating : .normal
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
        let hosting = MirrorHostingView(rootView: MirrorWindowView(session: session, model: model))
        hosting.sizingOptions = []
        hosting.onRestart = { [weak self] in self?.session.restart() }
        hosting.onHoverChanged = { [weak self] inside in self?.handleHover(inside) }
        hosting.onDragMoved = { [weak self] in self?.hasUserMoved = true }
        self.hosting = hosting
        panel.contentView = hosting

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.isHovering else { return }
            self.previousApp = nil
        }

        if let screen = activeScreen() {
            panel.setFrameOrigin(defaultOrigin(for: Self.size, on: screen))
        }
        observeMirrorSettings()
    }

    deinit {
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }

    func show() {
        session.startWhenReady = true
        session.prepareIfNeeded()
        if session.phase == .idle || {
            if case .failed = session.phase { return true }
            return false
        }() {
            session.start()
        }
        if session.phase == .live && session.latestFrame != nil {
            presentPanel()
        }
        observeSessionVisibility()
        observeVideoSize()
    }

    /// Device rotation arrives as a new encoder config, flipping
    /// `session.videoSize`. On an orientation flip, animate the panel to
    /// the new aspect; SwiftUI inside just fills the panel.
    private func observeVideoSize() {
        guard !isObservingVideoSize else { return }
        isObservingVideoSize = true
        withObservationTracking {
            _ = session.videoSize
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingVideoSize = false
                let landscape = self.session.videoSize.map { $0.width > $0.height }
                if landscape != self.lastLandscape {
                    self.lastLandscape = landscape
                    PersistentLogStore.shared.log(
                        "mirror · videoSize flip landscape=\(String(describing: landscape)) size=\(String(describing: self.session.videoSize)) frame=\(self.panel.frame) visible=\(self.panel.isVisible)")
                    if self.panel.isVisible {
                        self.rotateResizeTask?.cancel()
                        self.rotateGeneration &+= 1
                        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                        if reduceMotion {
                            self.rotateResizeTask = Task { @MainActor [weak self] in
                                await self?.fitToDevice(animated: false)
                            }
                        } else {
                            self.session.setRotating(true)
                            self.rotateResizeTask = Task { @MainActor [weak self] in
                                try? await Task.sleep(for: .milliseconds(50))
                                guard !Task.isCancelled else { return }
                                await self?.fitToDevice(animated: true)
                            }
                        }
                    }
                }
                self.observeVideoSize()
            }
        }
    }

    private func presentPanel() {
        panel.level = model.isMirrorAlwaysOnTop ? .floating : .normal
        if !panel.isVisible && !hasUserMoved, let screen = activeScreen() {
            panel.setFrameOrigin(defaultOrigin(for: panel.frame.size, on: screen))
        }
        onReadyToShow?()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
        installScrollMonitor()
        installMouseMonitor()
        installKeyMonitor()
        Task { @MainActor [weak self] in await self?.fitToDevice() }
    }

    private func observeSessionVisibility() {
        guard !isObservingSession else { return }
        isObservingSession = true
        withObservationTracking {
            _ = session.phase
            _ = session.latestFrame
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingSession = false
                switch self.session.phase {
                case .live:
                    if self.session.latestFrame != nil, !self.panel.isVisible {
                        self.presentPanel()
                    }
                    self.observeSessionVisibility()
                case .checking, .starting:
                    self.observeSessionVisibility()
                case .idle, .needsScrcpy, .failed:
                    PersistentLogStore.shared.log("mirror · session \(self.session.phase) -> hide panel")
                    self.hideWithoutStopping()
                }
            }
        }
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
    /// ⌘Esc as a Carbon system hotkey (no Accessibility permission, fires
    /// whether or not AdbBle is active). Registered while shown, removed
    /// in removeInputMonitors. The local monitor's ⌘Esc pre-guard stays
    /// as a second path; hide() is idempotent if both ever fire.
    private func registerQuitHotKey() {
        guard quitHotKey == nil else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let controller = Unmanaged<MirrorPanelController>
                    .fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async { [weak controller] in
                    guard let controller, controller.panel.isVisible else { return }
                    PersistentLogStore.shared.log("mirror · cmd-esc quit (hotkey)")
                    controller.hide()
                }
                return noErr
            },
            1, &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            &quitHotKeyHandler)
        var hotKeyID = EventHotKeyID(signature: 0x4144_424C, id: 1) // "ADBL"
        let registerStatus = RegisterEventHotKey(
            53, UInt32(cmdKey), hotKeyID, GetApplicationEventTarget(), 0, &quitHotKey)
        if handlerStatus != noErr || registerStatus != noErr {
            PersistentLogStore.shared.log(
                "mirror · cmd-esc hotkey failed handler=\(handlerStatus) register=\(registerStatus)")
        }
    }

    private func unregisterQuitHotKey() {
        if let quitHotKey {
            UnregisterEventHotKey(quitHotKey)
            self.quitHotKey = nil
        }
        if let quitHotKeyHandler {
            RemoveEventHandler(quitHotKeyHandler)
            self.quitHotKeyHandler = nil
        }
    }

    private func installKeyMonitor() {
        registerQuitHotKey()
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            // ⌘Esc first, any AdbBle window: while mirror visible it quits the
            // session. No menu equivalent exists for ⌘Esc, so nothing to beat.
            // (Local path only — dead while another app is frontmost; the
            // Carbon hotkey above is the system-wide path.)
            if event.type != .flagsChanged {
                let preFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if preFlags.isOnlyCommand, event.keyCode == 53, self.panel.isVisible {
                    if event.type == .keyDown {
                        PersistentLogStore.shared.log("mirror · cmd-esc quit (local monitor)")
                        self.hide()
                    }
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
            if flags.contains(.command), flags.contains(.control),
               !flags.contains(.option), !flags.contains(.shift),
               event.keyCode == 15 { // ⌃⌘R rotate device (native scrcpy MOD+r)
                if isDown { self.session.rotateDevice() }
                return nil
            }
            if flags.isOnlyOption, event.keyCode == 0x30 { // ⌥Tab -> phone Recents
                if !event.isARepeat { self.session.pressRecents(isDown: isDown) }
                return nil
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
        unregisterQuitHotKey()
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
        guard let device = session.displaySize, device.width > 0, device.height > 0 else { return inner }
        let aspect = device.width / device.height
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

    /// Panel size (8pt glass padding included) for an aspect: the long
    /// side is `preferredLongSide` in both orientations (540 portrait =
    /// 540 tall; 540 landscape = 540 wide, same footprint rotated),
    /// shrunk to fit the screen.
    static func fittedSize(aspect: CGFloat, preferredLongSide: CGFloat, available: NSSize) -> NSSize {
        let padding: CGFloat = 8
        guard aspect > 0 else { return NSSize(width: 300, height: 540) }
        let maxWidth = max(100, available.width - 2 * padding)
        let maxHeight = max(100, available.height - 2 * padding)
        var innerWidth: CGFloat
        var innerHeight: CGFloat
        if aspect >= 1 {
            innerWidth = min(preferredLongSide - 2 * padding, maxWidth)
            innerHeight = innerWidth / aspect
            if innerHeight > maxHeight {
                innerHeight = maxHeight
                innerWidth = innerHeight * aspect
            }
        } else {
            innerHeight = min(preferredLongSide - 2 * padding, maxHeight)
            innerWidth = innerHeight * aspect
            if innerWidth > maxWidth {
                innerWidth = maxWidth
                innerHeight = innerWidth / aspect
            }
        }
        return NSSize(
            width: (innerWidth + 2 * padding).rounded(),
            height: (innerHeight + 2 * padding).rounded())
    }

    /// Size the panel so the video area inside the 8pt glass padding
    /// exactly matches the current video aspect: no letterbox bars, glass
    /// frame intact. When `animated` is true, morphs the window smoothly
    /// while `session.isRotating` holds the video blurred.
    @MainActor
    private func fitToDevice(animated: Bool = false) async {
        if session.videoSize == nil { await session.refreshDeviceSize() }
        guard let video = session.displaySize, video.width > 0, video.height > 0 else {
            session.setRotating(false)
            return
        }
        let screen = panel.screen ?? activeScreen()
        let available = screen?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let newSize = Self.fittedSize(
            aspect: video.width / video.height,
            preferredLongSide: model.mirrorWindowHeight,
            available: available)
        guard panel.frame.size != newSize else {
            session.setRotating(false)
            return
        }
        let origin: NSPoint
        if !hasUserMoved, let screen {
            origin = defaultOrigin(for: newSize, on: screen)
        } else {
            let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
            var next = NSPoint(x: center.x - newSize.width / 2, y: center.y - newSize.height / 2)
            if let visible = screen?.visibleFrame {
                next.x = min(max(next.x, visible.minX), visible.maxX - newSize.width)
                next.y = min(max(next.y, visible.minY), visible.maxY - newSize.height)
            }
            origin = next
        }
        let targetFrame = NSRect(origin: origin, size: newSize)
        if animated {
            panel.minSize = NSSize(width: 120, height: 120)
            panel.maxSize = NSSize(width: 4000, height: 4000)
            let gen = rotateGeneration
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.26
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(targetFrame, display: true)
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.rotateGeneration == gen else { return }
                    self.panel.minSize = newSize
                    self.panel.maxSize = newSize
                    self.session.setRotating(false)
                }
            }
        } else {
            panel.minSize = newSize
            panel.maxSize = newSize
            panel.setFrame(targetFrame, display: true, animate: false)
            session.setRotating(false)
        }
        PersistentLogStore.shared.log(
            "mirror · fitToDevice new=\(newSize) origin=\(origin) animated=\(animated) screen=\(String(describing: screen?.frame)) visibleFrame=\(String(describing: screen?.visibleFrame))")
    }

    private func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func defaultOrigin(for size: NSSize, on screen: NSScreen) -> NSPoint {
        let visible = screen.visibleFrame
        let margin: CGFloat = 24
        return NSPoint(
            x: max(visible.minX, visible.maxX - size.width - margin),
            y: visible.midY - size.height / 2
        )
    }

    func hide() {
        hideWithoutStopping()
        session.stop()
    }

    private func hideWithoutStopping() {
        cancelHoverState()
        removeInputMonitors()
        panel.orderOut(nil)
    }

    /// App quit: stop the mirror first, then hide (no second stop).
    func shutdown() {
        cancelHoverState()
        removeInputMonitors()
        session.stop()
        panel.orderOut(nil)
    }

    private func handleHover(_ inside: Bool) {
        hoverWork?.cancel()
        hoverWork = nil
        if !inside {
            isHovering = false
            guard model.isMirrorHoverFocusEnabled else { return }
            guard hosting?.isDragging != true, NSEvent.pressedMouseButtons == 0 else { return }
            guard panel.isKeyWindow else {
                previousApp = nil
                return
            }
            if let app = previousApp, !app.isTerminated {
                app.activate()
            }
            previousApp = nil
            if session.phase == .live && model.isGattConnected && model.isMirrorScreenOffEnabled {
                session.setDisplayPower(on: false)
            }
            return
        }

        isHovering = true
        guard model.isMirrorHoverFocusEnabled else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isHovering, self.model.isMirrorHoverFocusEnabled, self.panel.isVisible else { return }
            if !self.panel.isKeyWindow,
               let front = NSWorkspace.shared.frontmostApplication,
               front.bundleIdentifier != Bundle.main.bundleIdentifier {
                self.previousApp = front
            }
            self.panel.makeKeyAndOrderFront(nil)
            NSApp.activate()
            self.wakePhoneIfAsleep()
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    private func cancelHoverState() {
        hoverWork?.cancel()
        hoverWork = nil
        isHovering = false
        previousApp = nil
    }

    private func wakePhoneIfAsleep() {
        if model.phoneScreenStateKnown && !model.isPhoneScreenOn {
            session.wakeDevice()
            if model.isGattConnected && model.isMirrorScreenOffEnabled {
                session.setDisplayPower(on: false, after: 0.30)
            }
        }
    }

    private func observeMirrorSettings() {
        withObservationTracking {
            _ = model.isMirrorAlwaysOnTop
            _ = model.mirrorSizeRaw
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.panel.level = self.model.isMirrorAlwaysOnTop ? .floating : .normal
                if self.panel.isVisible {
                    await self.fitToDevice()
                }
                self.observeMirrorSettings()
            }
        }
    }
}

extension MirrorPanelController: NSWindowDelegate {
    /// Wake sleeping phone when mirror gains focus (covers click-to-focus mode).
    func windowDidBecomeKey(_ notification: Notification) {
        wakePhoneIfAsleep()
    }

    func windowDidResignKey(_ notification: Notification) {
        if session.phase == .live && model.isGattConnected && model.isMirrorScreenOffEnabled {
            session.setDisplayPower(on: false)
        }
    }

    /// Any close path must still stop scrcpy + monitors.
    func windowWillClose(_ notification: Notification) {
        cancelHoverState()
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
    var onHoverChanged: ((Bool) -> Void)?
    var onDragMoved: (() -> Void)?
    private var hoverTrackingArea: NSTrackingArea?
    var isDragging: Bool { dragStart != nil }


    required init(rootView: MirrorWindowView) {
        super.init(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("MirrorHostingView is created in code only")
    }

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }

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
        onDragMoved?()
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
