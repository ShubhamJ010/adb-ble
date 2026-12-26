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
/// ⌘Esc closes it, and the mirror auto-starts on open.
final class MirrorPanelController: NSObject {
    private static let size = NSSize(width: 300, height: 540)

    private let panel: MirrorPanel
    private let session: MirrorSession
    private let model: AppModel
    private let usagePanel: MirrorUsagePanelController
    private let panelState = MirrorPanelState()
    private weak var hosting: MirrorHostingView?
    private var isObservingShortcuts = false
    private var lastRegisteredCloseChord: ShortcutChord?
    private var lastRegisteredRecordingState: Bool?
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
    var onOpenMirrorSettings: (() -> Void)?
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
    /// Local system-defined monitor: Mac media keys (volume/brightness/
    /// mute/power) drive the phone while the panel shows.
    private var mediaKeyMonitor: Any?
    /// ⌃⌘P power press is down on the phone (tap = toggle, hold = power menu).
    private var powerDown = false
    /// Side the panel snaps to on spawn/top-edge tap (default right edge).
    private var snapSide: SnapSide = .right
    /// Pocket mode: the tilted phone hides past the screen edge on
    /// `pocketSide`, leaving only a corner wedge visible.
    private var isPocketed = false
    private var pocketSide: SnapSide = .right
    /// Real phone-content size while pocketed (the panel frame is the larger
    /// rotated bounding box, so it cannot be read from `panel.frame`).
    private var pocketPhoneSize: NSSize?
    /// Invalidates stale pocket animation completions.
    private var pocketAnimationGeneration = 0
    /// Depth of the visible corner wedge and phone tilt while pocketed.
    static let pocketPeekWidth: CGFloat = 48
    static let pocketAngleDegrees: CGFloat = 15
    /// Cursor distance from the pocketed screen edge that reveals a hidden wedge.
    static let pocketEdgeRevealDistance: CGFloat = 12
    /// Compact upright Apps button shown above the peeking pocket corner.
    static let pocketAppsPanelSize: CGFloat = 46
    /// Shared smooth, quick motion for pocket, snap and resize.
    static let motionDuration: TimeInterval = 0.24
    /// Top glass bezel strip (matches `.padding(8)` outside the video) that
    /// owns horizontal snap and vertical resize gestures.
    static let topGestureHeight: CGFloat = 8
    static let autoPocketDelay: TimeInterval = 15
    /// Hard-release (stop scrcpy, keep quiet pocket wedge visible) after
    /// staying pocketed this long. Soft release happens immediately on pocket.
    static let pocketHardReleaseDelay: TimeInterval = 15
    /// Set by the app delegate when this launch should start pocketed.
    private var pendingPocketOnPresent = false
    /// Single-app package captured on pocket so hard-release reopen
    /// relaunches only that app, never the whole mirror.
    private var pocketSingleAppPackage: String?
    private var pocketAppsPanel: NSPanel?
    private var pocketAppsVisible = false
    private var isHoveringPocketApps = false
    private var isPocketAppsPopoverOpen = false
    private var pocketMouseMonitor: Any?
    private var autoPocketWork: DispatchWorkItem?
    private var pocketAutoHideWork: DispatchWorkItem?
    private var pocketReleaseWork: DispatchWorkItem?
    private var isPocketEdgeHidden = false
    private var isPocketSoftReleased = false
    private var isPocketHardReleased = false
    private var isObservingAutoPocket = false
    /// Pending mirror start from an idle/hard-released pocket while ADB is
    /// still connecting. Cleared when hidden or pocketed again.
    private var pendingMirrorStart = false
    private var pendingMirrorStartPackage: String?
    private var isObservingPendingAdb = false

    private var isSingleAppMode: Bool {
        session.singleAppPackage != nil || session.requestedSingleAppPackage != nil
    }

    enum TopSwipeAction: Equatable {
        case none
        case snap(SnapSide)
        case resize(Int)
    }

    /// Pocketed window frame (rotated bounding box), content frame inside
    /// that window, and content rotation in degrees (positive = CCW).
    struct PocketLayout: Equatable {
        let frame: NSRect
        let contentFrame: NSRect
        let rotation: CGFloat
    }
    /// ⌥E shade toggle state: true while shade/quick-tiles opened by ⌥E.
    private var shadeOpen = false
    /// Timestamp of ⌥E shade open; E within 1s expands quick tiles.
    private var shadeOpenedAt: Date?
    /// True once quick tiles opened for this shade session (E latches once).
    private var quickSettingsOpen = false

    var isVisible: Bool { panel.isVisible }
    /// True while the mirror panel itself is the key window (its ⌃⌘S is the
    /// phone screenshot shortcut, not the global stream hotkey).
    var isPanelKeyWindow: Bool { panel.isKeyWindow }
    /// True while the settings window must not drop the app back to accessory:
    /// single-app mirror with its Dock icon enabled owns the regular policy.
    var keepsRegularActivation: Bool {
        panel.isVisible && session.singleAppPackage != nil && model.isMirrorDockIconEnabled
    }

    enum SnapSide: Equatable {
        case left
        case right
    }

    /// Mac media key (NX_KEYTYPE_*, ev_keymap.h) mapped to a phone action.
    enum MediaKeyAction: Equatable {
        case volumeUp
        case volumeDown
        case brightnessUp
        case brightnessDown
        case mute
        case power
    }
    /// System-wide ⌘Esc hotkey, registered only while the panel shows:
    /// a local monitor never fires while another app is frontmost, and
    /// watching a video means the mouse (and focus) is usually elsewhere.
    private var quitHotKey: EventHotKeyRef?
    private var quitHotKeyHandler: EventHandlerRef?
    /// Bundle icon restored (invisibly, while accessory) when the mirror closes.
    private let defaultAppIcon = NSImage(named: NSImage.applicationIconName)
    /// Fetches the mirrored app's icon for the Dock while single-app mode runs.
    private var appIconTask: Task<Void, Never>?

    init(session: MirrorSession, model: AppModel) {
        self.session = session
        self.model = model
        self.usagePanel = MirrorUsagePanelController(model: model)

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
        let hosting = MirrorHostingView(
            rootView: makeRootView()
        )
        hosting.sizingOptions = []
        hosting.onRestart = { [weak self] in self?.session.restart() }
        hosting.onRestartChordMatches = { [weak self] event in
            guard let self else { return false }
            return self.model.shortcuts.mirrorChord(for: .restart).matches(event)
        }
        hosting.onHoverChanged = { [weak self] inside in self?.handleHover(inside) }
        hosting.onDragMoved = { [weak self] in self?.hasUserMoved = true }
        hosting.onThreeFingerTap = { [weak self] in
            guard let self else { return }
            self.setPocketed(!self.isPocketed)
        }
        hosting.onTopEdgeTap = { [weak self] in self?.toggleSnapSide() }
        hosting.onTwoFingerHold = { [weak self] point in self?.handleTwoFingerHold(at: point) }
        hosting.onTwoFingerSwipe = { [weak self] dx, dy, startedInTopStrip in
            self?.handleTwoFingerSwipe(dx: dx, dy: dy, startedInTopStrip: startedInTopStrip)
        }
        self.hosting = hosting
        panel.contentView = hosting
        usagePanel.onDismiss = { [weak self] in
            guard let self, self.panel.isVisible else { return }
            self.panel.makeKeyAndOrderFront(nil)
        }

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
        observeAutoPocket()
        observeMirrorShortcuts()
    }

    private func makeRootView(
        pocketSide: SnapSide = .right,
        pocketPhoneSize: CGSize? = nil,
        pocketedPackage: String? = nil
    ) -> MirrorWindowView {
        MirrorWindowView(
            session: session,
            model: model,
            panelState: panelState,
            pocketSide: pocketSide,
            pocketPhoneSize: pocketPhoneSize,
            pocketedPackage: pocketedPackage,
            onExitSingleApp: { [weak self] in
                self?.switchMirrorMode(to: nil)
            },
            quickSettingsActions: MirrorQuickSettingsActions(
                onSetSnapSide: { [weak self] side in
                    self?.snapMirror(to: side)
                },
                onClose: { [weak self] in
                    self?.setQuickSettingsOpen(false)
                },
                onPocket: { [weak self] in
                    self?.setQuickSettingsOpen(false)
                    self?.setPocketed(true)
                },
                onRotate: { [weak self] in
                    self?.session.rotateDevice()
                },
                onScreenshot: { [weak self] in
                    self?.session.takeScreenshot()
                },
                onOpenAllSettings: { [weak self] in
                    self?.setQuickSettingsOpen(false)
                    self?.onOpenMirrorSettings?()
                }
            )
        )
    }

    private func setQuickSettingsOpen(_ open: Bool) {
        let next = open && !isPocketed
        guard panelState.isQuickSettingsOpen != next else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            panelState.isQuickSettingsOpen = next
        } else {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                panelState.isQuickSettingsOpen = next
            }
        }
    }

    deinit {
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }

    func show(
        targetPackage: String? = nil,
        pocketOnPresent: Bool = false,
        idleOnPresent: Bool = false
    ) {
        pendingPocketOnPresent = pocketOnPresent
        session.requestedSingleAppPackage = targetPackage
        appIconTask?.cancel()
        appIconTask = nil
        if let targetPackage, model.isMirrorDockIconEnabled {
            applySingleAppDockIcon(package: targetPackage)
        } else {
            // Dock icon is opt-in (Settings → Mirror, default off); full
            // mirror never gets one. Menu-bar only — no Dock icon at all.
            hideDockIcon()
        }
        if idleOnPresent && pocketOnPresent && targetPackage == nil
            && !session.isMirroring && !session.startWhenReady {
            // Attach the pocket wedge idle: never start ADB/scrcpy on launch.
            // Opening the pocket (or picking an app) starts the mirror.
            cancelPocketReleaseWork()
            isPocketSoftReleased = false
            isPocketHardReleased = true
            pocketSingleAppPackage = nil
            pendingMirrorStart = false
            pendingMirrorStartPackage = nil
            session.markPocketIdle()
            presentPanel()
            observeSessionVisibility()
            observeVideoSize()
            return
        }
        if !pocketOnPresent, panel.isVisible, isPocketed {
            // CLI / notification / tile opened a live mirror from a pocketed
            // wedge: bring the panel out instead of keeping it pocketed.
            cancelPocketReleaseWork()
            isPocketSoftReleased = false
            isPocketHardReleased = false
            setPocketed(false)
        }
        session.startWhenReady = true
        session.prepareIfNeeded()
        if session.phase == .idle || {
            if case .failed = session.phase { return true }
            return false
        }() {
            session.start()
        }
        if (session.phase == .live && session.latestFrame != nil)
            || (!pocketOnPresent && !panel.isVisible) {
            presentPanel()
        }
        observeSessionVisibility()
        observeVideoSize()
        scheduleAutoPocketIfNeeded()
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
        let pocketOnPresent = pendingPocketOnPresent
        pendingPocketOnPresent = false
        if pocketOnPresent {
            // orderFrontRegardless: an accessory app is not active at launch,
            // and a plain orderFront can leave the pocket wedge unseen until
            // the user removes and reopens it.
            panel.orderFrontRegardless()
        } else {
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        installScrollMonitor()
        installMouseMonitor()
        installKeyMonitor()
        installMediaKeyMonitor()
        if pocketOnPresent {
            setPocketed(true, animated: false)
            // Re-assert once the run loop has settled: the launch-time wedge
            // must be on screen without a Remove → Mirror round trip.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPocketed, self.panel.isVisible else { return }
                self.panel.orderFrontRegardless()
                self.pocketAppsPanel?.orderFrontRegardless()
            }
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.fitToDevice()
        }
        scheduleAutoPocketIfNeeded()
        usagePanel.showIfFirstRun(on: activeScreen())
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
                if self.session.isAudioOnly || self.session.requestedAudioOnly {
                    self.observeSessionVisibility()
                    return
                }
                switch self.session.phase {
                case .live:
                    if self.session.latestFrame != nil, !self.panel.isVisible {
                        self.presentPanel()
                    }
                    self.observeSessionVisibility()
                case .checking, .starting:
                    if !self.pendingPocketOnPresent, !self.panel.isVisible {
                        self.presentPanel()
                    }
                    self.observeSessionVisibility()
                case .idle, .needsScrcpy, .failed:
                    if self.isPocketed,
                       self.isPocketHardReleased || self.model.isMirrorPocketAlwaysEnabled,
                       self.session.phase == .idle {
                        self.observeSessionVisibility()
                        return
                    }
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
            if self.panelState.isQuickSettingsOpen { return event }
            self.hosting?.cancelTwoFingerHold()
            self.handleScroll(event)
            return nil
        }
    }

    private func installMouseMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown]
        ) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            if event.type == .rightMouseDown {
                // Pocketed: no phone input; secondary click does nothing.
                if self.isPocketed { return nil }
                // Two-finger tap/click (synthetic secondary click) triggers
                // Android long-press at the pointer.
                if let view = self.panel.contentView {
                    let point = view.convert(event.locationInWindow, from: nil)
                    self.handleTwoFingerHold(at: point)
                }
                return nil
            }
            if self.isPocketed {
                // Click on the peek wedge brings the mirror back (no phone tap).
                if event.type == .leftMouseDown { self.setPocketed(false) }
                return nil
            }
            if self.panelState.isQuickSettingsOpen {
                // Let SwiftUI handle quick settings controls and backdrop dismissal.
                return event
            }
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
        // The glass frame strip is for drag/top-edge tap, never a phone tap.
        if hosting?.isFrameStripPoint(point) == true { return false }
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

    /// System keys handled here (both edges consumed, no HID leak, unless
    /// noted): Esc = close Quick Settings or Android Back, Q/⌘Q passthrough
    /// for app quit, and remaining chords come from `ShortcutStore` (with
    /// `⌘,` Quick Settings and `⌘/`/`⌘?` Guide fixed). Everything else → UHID.
    /// Modifier-only changes arrive as flagsChanged (never keyDown).
    /// ⌘Esc as a Carbon system hotkey (no Accessibility permission, fires
    /// whether or not AdbBle is active). Registered while shown, removed
    /// in removeInputMonitors. The local monitor's ⌘Esc pre-guard stays
    /// as a second path; hide() is idempotent if both ever fire.
    private func registerQuitHotKey() {
        let closeChord = model.shortcuts.mirrorChord(for: .close)
        let recording = model.shortcuts.isRecording
        if lastRegisteredCloseChord == closeChord, lastRegisteredRecordingState == recording {
            return
        }
        unregisterQuitHotKey()
        lastRegisteredCloseChord = closeChord
        lastRegisteredRecordingState = recording
        guard !recording else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData, let event else { return noErr }
                // Only react to our own close hotkey; another Carbon hotkey
                // (e.g. ⌃⌘V clipboard) also lands on the app event target.
                var fired = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &fired
                )
                guard paramStatus == noErr, fired.signature == 0x4144_424C, fired.id == 1 else {
                    return OSStatus(eventNotHandledErr)
                }
                let controller = Unmanaged<MirrorPanelController>
                    .fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async { [weak controller] in
                    guard let controller, controller.panel.isVisible,
                          !controller.model.shortcuts.isRecording else { return }
                    PersistentLogStore.shared.log("mirror · close shortcut (hotkey)")
                    controller.closeMirrorByShortcut()
                }
                return noErr
            },
            1, &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            &quitHotKeyHandler)
        let hotKeyID = EventHotKeyID(signature: 0x4144_424C, id: 1) // "ADBL"
        let registerStatus = RegisterEventHotKey(
            closeChord.keyCode, closeChord.modifiers, hotKeyID, GetApplicationEventTarget(), 0, &quitHotKey)
        if handlerStatus != noErr || registerStatus != noErr {
            PersistentLogStore.shared.log(
                "mirror · close hotkey failed handler=\(handlerStatus) register=\(registerStatus)")
        }
    }

    private func observeMirrorShortcuts() {
        guard !isObservingShortcuts else { return }
        isObservingShortcuts = true
        withObservationTracking {
            _ = model.shortcuts.revision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingShortcuts = false
                if self.panel.isVisible {
                    self.registerQuitHotKey()
                }
                self.observeMirrorShortcuts()
            }
        }
    }

    private func unregisterQuitHotKey() {
        lastRegisteredCloseChord = nil
        lastRegisteredRecordingState = nil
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
            let shortcuts = self.model.shortcuts
            // Close shortcut first, any AdbBle window while mirror visible.
            // Skip while a shortcut recorder is capturing a new binding.
            if event.type != .flagsChanged, !shortcuts.isRecording,
               shortcuts.mirrorChord(for: .close).matches(event), self.panel.isVisible {
                if event.type == .keyDown {
                    PersistentLogStore.shared.log("mirror · close shortcut (local monitor)")
                    self.closeMirrorByShortcut()
                }
                return nil
            }
            guard event.window === self.panel else { return event }
            if event.type == .flagsChanged {
                self.session.handleModifierFlags(event.modifierFlags)
                return nil
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isDown = event.type == .keyDown
            if flags.isPlain, event.keyCode == 53 { // Esc -> close Quick Settings, else Android Back
                if self.panelState.isQuickSettingsOpen {
                    if isDown { self.setQuickSettingsOpen(false) }
                } else if self.session.phase == .live {
                    self.session.pressBack(isDown: isDown)
                } else if isDown {
                    self.hide()
                }
                return nil
            }
            if flags.isOnlyCommand, event.keyCode == 43 { // ⌘, toggle Quick Settings (fixed)
                if isDown, !event.isARepeat, !self.isPocketed {
                    self.setQuickSettingsOpen(!self.panelState.isQuickSettingsOpen)
                }
                return nil
            }
            if self.panelState.isQuickSettingsOpen {
                // Keep other mirror shortcuts from firing behind the open sheet.
                return event
            }
            if flags.contains(.command), !flags.contains(.control), !flags.contains(.option),
               event.keyCode == 44 { // ⌘/ or ⌘? show shortcut & gesture guide (fixed)
                if isDown, !event.isARepeat {
                    self.usagePanel.show(on: self.panel.screen ?? self.activeScreen())
                }
                return nil
            }
            if shortcuts.mirrorChord(for: .home).matches(event) {
                self.session.pressHome(isDown: isDown)
                return nil
            }
            if shortcuts.mirrorChord(for: .pocket).matches(event) {
                if isDown, !event.isARepeat { self.setPocketed(!self.isPocketed) }
                return nil
            }
            if shortcuts.mirrorChord(for: .restart).matches(event) {
                return isDown ? event : nil
            }
            if Self.isPassthroughQuitKey(flags: flags, keyCode: event.keyCode) {
                // ⌘Q: don't consume — AppKit menu dispatch runs Quit
                // (terminate stops the mirror first via the app delegate).
                return isDown ? event : nil
            }
            if shortcuts.mirrorChord(for: .rotate).matches(event) {
                if isDown, !event.isARepeat { self.session.rotateDevice() }
                return nil
            }
            let powerChord = shortcuts.mirrorChord(for: .power)
            if event.keyCode == UInt16(powerChord.keyCode),
               isDown ? powerChord.matches(event)
                      : (powerChord.matches(event) || self.powerDown) {
                // Power: tap = toggle, hold = power menu.
                if isDown {
                    if !event.isARepeat, !self.powerDown {
                        self.powerDown = true
                        self.session.pressPowerHold()
                    }
                } else if self.powerDown {
                    self.powerDown = false
                    self.session.releasePowerHold()
                }
                return nil
            }
            if shortcuts.mirrorChord(for: .toggleSingleApp).matches(event) {
                if isDown, !event.isARepeat {
                    if self.isSingleAppMode {
                        PersistentLogStore.shared.log("mirror · toggle-app -> full mirror")
                        self.switchMirrorMode(to: nil)
                    } else {
                        self.popOutCurrentApp()
                    }
                }
                return nil
            }
            if shortcuts.mirrorChord(for: .screenshot).matches(event) {
                if isDown, !event.isARepeat { self.session.takeScreenshot() }
                return nil
            }
            if shortcuts.mirrorChord(for: .volumeUp).matches(event) {
                if isDown { self.session.pressVolumeUp() }
                return nil
            }
            if shortcuts.mirrorChord(for: .volumeDown).matches(event) {
                if isDown { self.session.pressVolumeDown() }
                return nil
            }
            if shortcuts.mirrorChord(for: .mute).matches(event) {
                if isDown { self.session.pressMute() }
                return nil
            }
            if shortcuts.mirrorChord(for: .recents).matches(event) {
                if !event.isARepeat { self.session.pressRecents(isDown: isDown) }
                return nil
            }
            let shadeChord = shortcuts.mirrorChord(for: .shade)
            let isShadeFollowUp = shadeChord.matches(event)
                || ((flags.isPlain || flags.isOnlyOption) && event.keyCode == UInt16(shadeChord.keyCode))
            if isShadeFollowUp,
               self.shadeOpen, !self.quickSettingsOpen,
               let openedAt = self.shadeOpenedAt,
               Date().timeIntervalSince(openedAt) <= 1.0 { // repeat key within 1s -> quick tiles
                if isDown, !event.isARepeat {
                    self.session.expandQuickSettings()
                    self.quickSettingsOpen = true
                    self.shadeOpenedAt = nil
                }
                return nil
            }
            if shadeChord.matches(event) {
                if isDown, !event.isARepeat { self.toggleShade() }
                return nil
            }
            if flags.isPlain, event.keyCode == 0x61 || event.keyCode == 0x71 {
                // F6 (DND/moon) / F15 (power) in F-key mode: phone power toggle.
                if isDown, !event.isARepeat { self.session.pressPowerToggle() }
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

    /// ⌥E: open shade when closed, collapse both panels when open.
    private func toggleShade() {
        if shadeOpen {
            session.collapsePanels()
            shadeOpen = false
            quickSettingsOpen = false
            shadeOpenedAt = nil
        } else {
            session.expandNotifications()
            shadeOpen = true
            quickSettingsOpen = false
            shadeOpenedAt = Date()
        }
    }

    /// Mac media keys arrive as system-defined events (subtype 8, NX
    /// aux-control buttons). Only while the panel is hovered or key does a
    /// mapped key drive the phone (consumed); otherwise it passes through
    /// untouched so Mac volume/brightness behave normally. Note: consuming
    /// here stops app dispatch only — the system still acts on the key, so
    /// Mac volume moves too while focused (no-Accessibility limit).
    /// Unmapped codes pass through and are logged once per press so an
    /// undocumented key (e.g. Focus) is seen.
    private func installMediaKeyMonitor() {
        guard mediaKeyMonitor == nil else { return }
        mediaKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .systemDefined) { [weak self] event in
            guard let self, self.panel.isVisible,
                  self.isHovering || self.panel.isKeyWindow else { return event }
            guard event.subtype.rawValue == 8 else { return event }
            let code = Int((event.data1 >> 16) & 0xFF)
            let stateByte = Int((event.data1 >> 8) & 0xFF)
            guard let action = Self.mediaKeyAction(code: code, stateByte: stateByte) else {
                if Self.isMediaKeyDown(stateByte: stateByte) {
                    PersistentLogStore.shared.log("mirror · media key unmapped code=\(code)")
                }
                return event
            }
            switch action {
            case .volumeUp: self.session.pressVolumeUp()
            case .volumeDown: self.session.pressVolumeDown()
            case .brightnessUp: self.session.pressBrightnessUp()
            case .brightnessDown: self.session.pressBrightnessDown()
            case .mute: self.session.pressMute()
            case .power: self.session.pressPowerToggle()
            }
            return nil
        }
    }

    /// NX_KEYTYPE decode (ev_keymap.h: sound 0/1, brightness 2/3, power 6,
    /// mute 7). Down and auto-repeat act; key-up returns nil like unmapped.
    static func mediaKeyAction(code: Int, stateByte: Int) -> MediaKeyAction? {
        guard isMediaKeyDown(stateByte: stateByte) else { return nil }
        switch code {
        case 0: return .volumeUp
        case 1: return .volumeDown
        case 2: return .brightnessUp
        case 3: return .brightnessDown
        case 6: return .power
        case 7: return .mute
        default: return nil
        }
    }

    /// State byte: 0x0A = down, 0x0C = repeat (Chromium form); some sources
    /// report the phase in the high nibble (0xA0/0xC0) — accept both.
    static func isMediaKeyDown(stateByte: Int) -> Bool {
        stateByte == 0x0A || stateByte == 0x0C
            || (stateByte >> 4) == 0x0A || (stateByte >> 4) == 0x0C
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
        if let mediaKeyMonitor {
            NSEvent.removeMonitor(mediaKeyMonitor)
        }
        mediaKeyMonitor = nil
        if powerDown {
            powerDown = false
            session.releasePowerHold()
        }
        unregisterQuitHotKey()
        dragUnitPoint = nil
    }

    private func handleScroll(_ event: NSEvent) {
        guard session.phase == .live, !isPocketed else { return }
        let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
        if Self.isInTopGestureBand(screenY: screenPoint.y, panelMaxY: panel.frame.maxY) {
            return
        }
        // Any scroll starting inside the video cancels top-bezel swipe state so
        // video scrolls can never trigger window snap/resize.
        hosting?.cancelTopStripSwipe()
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

    static let singleAppStatusBarHeight: CGFloat = 22

    private var activeTopInset: CGFloat {
        (session.singleAppPackage ?? session.requestedSingleAppPackage) != nil
            ? Self.singleAppStatusBarHeight
            : 0
    }

    /// The aspect-fitted video inside the 8pt glass padding (plus the
    /// synthetic status bar strip in single-app mode). Uses the device
    /// aspect (same as the stream's), so no layout plumbing is needed.
    private func videoRect(in view: NSView) -> NSRect {
        let topInset = activeTopInset
        let inner = NSRect(
            x: view.bounds.minX + 8,
            y: view.bounds.minY + 8 + (view.isFlipped ? topInset : 0),
            width: view.bounds.width - 16,
            height: view.bounds.height - 16 - topInset
        )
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
    /// ⌘Q classification for monitor passthrough: plain ⌘ only (⇧⌘Q stays
    /// phone input), Caps Lock bit ignored via `isOnlyCommand`.
    static func isPassthroughQuitKey(flags: NSEvent.ModifierFlags, keyCode: UInt16) -> Bool {
        flags.isOnlyCommand && keyCode == 12
    }

    static func fittedSize(
        aspect: CGFloat,
        preferredLongSide: CGFloat,
        available: NSSize,
        topInset: CGFloat = 0
    ) -> NSSize {
        let padding: CGFloat = 8
        guard aspect > 0 else { return NSSize(width: 300, height: 540 + topInset) }
        let maxWidth = max(100, available.width - 2 * padding)
        let maxHeight = max(100, available.height - 2 * padding - topInset)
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
            height: (innerHeight + 2 * padding + topInset).rounded())
    }

    /// Size the panel so the video area inside the 8pt glass padding
    /// exactly matches the current video aspect: no letterbox bars, glass
    /// frame intact. When `animated` is true, morphs the window smoothly
    /// while `session.isRotating` holds the video blurred.
    @MainActor
    private func fitToDevice(animated: Bool = false) async {
        // Keep the idle pocket wedge off ADB: it only fits once a mirror
        // run has started (or from cached size, without a shell call).
        if session.videoSize == nil, session.phase != .idle {
            await session.refreshDeviceSize()
        }
        guard let video = session.displaySize, video.width > 0, video.height > 0 else {
            session.setRotating(false)
            return
        }
        let screen = panel.screen ?? activeScreen()
        let available = screen?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let newSize = Self.fittedSize(
            aspect: video.width / video.height,
            preferredLongSide: model.mirrorWindowHeight,
            available: available,
            topInset: activeTopInset)
        if isPocketed {
            guard pocketPhoneSize != newSize else {
                session.setRotating(false)
                return
            }
            if let screen {
                applyPocketLayout(
                    phoneSize: newSize, side: pocketSide,
                    visibleFrame: screen.visibleFrame, animated: false)
            }
            session.setRotating(false)
            PersistentLogStore.shared.log(
                "mirror · fitToDevice pocketed new=\(newSize) side=\(pocketSide == .left ? "left" : "right")")
            return
        }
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
            rotateGeneration &+= 1
            let gen = rotateGeneration
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.motionDuration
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
        Self.snapOrigin(size: size, side: snapSide, visibleFrame: screen.visibleFrame)
    }

    /// Two-finger tap-or-hold over the video: Android long-press at the
    /// pointer (see `MirrorSession.handleLongPress`). Tap and press
    /// recognizers can both fire for one gesture — debounce to one.
    private var lastLongPressAt: Date = .distantPast

    private func handleTwoFingerHold(at point: NSPoint) {
        guard !isPocketed, session.phase == .live, let view = panel.contentView else { return }
        let now = Date()
        guard now.timeIntervalSince(lastLongPressAt) > 0.8 else { return }
        lastLongPressAt = now
        guard let unit = unitPoint(for: point, in: videoRect(in: view)) else { return }
        PersistentLogStore.shared.log("mirror · two-finger hold -> long-press")
        session.handleLongPress(atUnitPoint: unit)
    }

    /// Top-edge click: toggle snapped side. A panel the user dragged
    /// elsewhere snaps back to the left (see `nextSnapSide`).
    private func toggleSnapSide() {
        guard !isPocketed, let screen = panel.screen ?? activeScreen() else { return }
        let next = Self.nextSnapSide(
            currentOrigin: panel.frame.origin, size: panel.frame.size,
            visibleFrame: screen.visibleFrame)
        snapMirror(to: next)
    }

    /// Move the upright mirror to a snap edge with the shared smooth motion.
    private func snapMirror(to side: SnapSide, animated: Bool = true) {
        guard !isPocketed, let screen = panel.screen ?? activeScreen() else { return }
        snapSide = side
        panelState.snapSide = side
        hasUserMoved = false
        let origin = Self.snapOrigin(
            size: panel.frame.size, side: side, visibleFrame: screen.visibleFrame)
        let target = NSRect(origin: origin, size: panel.frame.size)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.motionDuration
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(target, display: true)
            }
        } else {
            panel.setFrame(target, display: true, animate: false)
        }
        PersistentLogStore.shared.log("mirror · snap \(side == .left ? "left" : "right")")
    }

    /// Change the window size preset one step (-1 smaller, +1 larger).
    private func resizeMirror(by step: Int) {
        let next = AppModel.resizedMirrorSizeRaw(model.mirrorSizeRaw, direction: step)
        guard next != model.mirrorSizeRaw else { return }
        model.mirrorSizeRaw = next
        PersistentLogStore.shared.log("mirror · resize \(next) (top swipe)")
    }

    // MARK: - Trackpad gestures

    static func isInTopGestureBand(
        screenY: CGFloat,
        panelMaxY: CGFloat,
        height: CGFloat = topGestureHeight
    ) -> Bool {
        screenY >= panelMaxY - height
    }

    static func topSwipeAction(dx: CGFloat, dy: CGFloat) -> TopSwipeAction {
        let threshold = MirrorTouchGestureState.swipeThreshold
        if abs(dx) >= abs(dy) {
            guard abs(dx) >= threshold else { return .none }
            return .snap(dx < 0 ? .left : .right)
        }
        guard abs(dy) >= threshold else { return .none }
        return .resize(dy > 0 ? 1 : -1)
    }

    /// Two-finger swipe on the trackpad. Pocketed: only the inward direction
    /// restores the mirror. Upright: only when the gesture started in the 8pt
    /// top glass bezel strip; horizontal swipes snap, vertical swipes resize.
    private func handleTwoFingerSwipe(dx: CGFloat, dy: CGFloat, startedInTopStrip: Bool) {
        if isPocketed {
            let towardInside = pocketSide == .right ? dx < 0 : dx > 0
            if abs(dx) > abs(dy), towardInside { setPocketed(false) }
            return
        }
        guard startedInTopStrip else { return }
        switch Self.topSwipeAction(dx: dx, dy: dy) {
        case .none:
            break
        case .snap(let side):
            snapMirror(to: side)
        case .resize(let step):
            resizeMirror(by: step)
        }
    }

    // MARK: - Pocket mode

    /// Enter or leave pocket mode. Pocketed: the phone tilts and slides past
    /// the screen edge, leaving only a `pocketPeekWidth`-deep corner wedge
    /// visible. Restore animates it upright back to the snapped edge. Phone
    /// input is off while pocketed; click the wedge or swipe inward restores.
    func setPocketed(_ pocketed: Bool, animated: Bool = true) {
        guard pocketed != isPocketed, panel.isVisible else { return }
        guard let screen = panel.screen ?? activeScreen() else { return }
        let visible = screen.visibleFrame
        if pocketed {
            let size = panel.frame.size
            let side = Self.pocketSide(
                origin: panel.frame.origin, size: size, visibleFrame: visible)
            pocketSide = side
            snapSide = side
            panelState.snapSide = side
            panelState.isQuickSettingsOpen = false
            hasUserMoved = false
            cancelHoverState()
            hosting?.cancelTwoFingerHold()
            pocketSingleAppPackage = session.singleAppPackage ?? session.requestedSingleAppPackage
            if session.singleAppPackage != nil {
                session.detachSingleAppKeyboard()
            }
            if isSingleAppMode {
                appIconTask?.cancel()
                appIconTask = nil
                hideDockIcon()
            }
            pocketPhoneSize = size
            isPocketed = true
            isPocketEdgeHidden = false
            cancelAutoPocketWork()
            cancelPocketAutoHideWork()
            pendingMirrorStart = false
            pendingMirrorStartPackage = nil
            if !isPocketHardReleased {
                schedulePocketReleaseIfNeeded()
            }
            applyPocketLayout(
                phoneSize: size, side: side, visibleFrame: visible, animated: animated)
            schedulePocketAutoHideIfNeeded()
            PersistentLogStore.shared.log(
                "mirror · pocket in side=\(side == .left ? "left" : "right")")
        } else {
            let size = pocketPhoneSize ?? panel.frame.size
            let wasSoftReleased = isPocketSoftReleased
            let wasHardReleased = isPocketHardReleased
            let wasAudioOnly = session.isAudioOnly || session.requestedAudioOnly
            let relaunchPackage = pocketSingleAppPackage
            pocketSingleAppPackage = nil
            isPocketSoftReleased = false
            isPocketHardReleased = false
            isPocketEdgeHidden = false
            cancelPocketReleaseWork()
            cancelPocketAutoHideWork()
            isPocketed = false
            pocketPhoneSize = nil
            hidePocketAppsButton()
            panel.ignoresMouseEvents = false
            let origin = Self.snapOrigin(size: size, side: pocketSide, visibleFrame: visible)
            restoreFromPocket(
                phoneSize: size, origin: origin, animated: animated)
            if wasAudioOnly {
                session.requestedAudioOnly = false
                session.stop()
                startMirrorWhenReady(package: nil)
            } else if wasHardReleased {
                if let relaunchPackage, model.isMirrorDockIconEnabled {
                    applySingleAppDockIcon(package: relaunchPackage)
                }
                startMirrorWhenReady(package: relaunchPackage)
            } else {
                if wasSoftReleased && relaunchPackage == nil {
                    session.setSoftKeyboardVisible(false)
                    if model.isGattConnected && model.isMirrorScreenOffEnabled {
                        session.setDisplayPower(on: false, after: 0.30)
                    }
                }
                wakePhoneIfAsleep()
            }
            if !panel.isKeyWindow,
               let front = NSWorkspace.shared.frontmostApplication,
               front.bundleIdentifier != Bundle.main.bundleIdentifier {
                previousApp = front
            }
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate()
            scheduleAutoPocketIfNeeded()
            PersistentLogStore.shared.log(
                "mirror · pocket out side=\(pocketSide == .left ? "left" : "right")")
        }
    }

    /// Move the panel into the settled on-screen pocket wedge slice.
    /// Keeping the window strictly inside `visibleFrame` guarantees macOS
    /// Space switching never drags off-screen pixels across desktops, and
    /// keeping `panel.contentView = hosting` leaves touch/scroll untouched.
    private func applyPocketLayout(
        phoneSize: NSSize,
        side: SnapSide,
        visibleFrame: NSRect,
        animated: Bool
    ) {
        let layout = Self.pocketLayout(phoneSize: phoneSize, side: side, visibleFrame: visibleFrame)
        let clippedFrame = Self.pocketClippedFrame(layout: layout, visibleFrame: visibleFrame)
        pocketPhoneSize = phoneSize
        pocketAnimationGeneration &+= 1
        let generation = pocketAnimationGeneration
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let offEdgeOriginX: CGFloat = side == .right
            ? visibleFrame.maxX
            : visibleFrame.minX - clippedFrame.width

        let showWedge = { [weak self] (fadeIn: Bool) in
            guard let self, self.pocketAnimationGeneration == generation, self.isPocketed else { return }
            self.panel.minSize = NSSize(width: 1, height: 1)
            self.panel.maxSize = NSSize(width: 4000, height: 4000)
            self.panel.ignoresMouseEvents = false
            self.isPocketEdgeHidden = false
            self.model.isMirrorPocketed = true
            self.hosting?.autoresizingMask = [.width, .height]
            self.hosting?.layer?.masksToBounds = true
            self.hosting?.rootView = self.makeRootView(
                pocketSide: side,
                pocketPhoneSize: phoneSize,
                pocketedPackage: self.pocketSingleAppPackage
            )
            self.panel.hasShadow = false
            let startFrame = fadeIn
                ? NSRect(x: offEdgeOriginX, y: clippedFrame.minY,
                         width: clippedFrame.width, height: clippedFrame.height)
                : clippedFrame
            self.panel.setFrame(startFrame, display: true, animate: false)
            self.hosting?.frame = NSRect(origin: .zero, size: clippedFrame.size)
            self.panel.minSize = clippedFrame.size
            self.panel.maxSize = clippedFrame.size
            if fadeIn {
                self.panel.alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    context.allowsImplicitAnimation = true
                    self.panel.animator().setFrame(clippedFrame, display: true)
                    self.panel.animator().alphaValue = 1
                }
            } else {
                self.panel.alphaValue = 1
            }
        }

        if animated && !reduceMotion {
            let exitShift: CGFloat = side == .right ? 48 : -48
            var exitFrame = panel.frame
            exitFrame.origin.x += exitShift
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(exitFrame, display: false)
                panel.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in
                    showWedge(true)
                }
            }
        } else {
            showWedge(false)
        }
        showPocketAppsButton(phoneSize: phoneSize, side: side, visibleFrame: visibleFrame)
    }

    /// Leave the pocket wedge and smoothly slide/fade the upright panel back
    /// to its snap position without resizing `NSHostingView` mid-animation.
    private func restoreFromPocket(phoneSize: NSSize, origin: NSPoint, animated: Bool) {
        let targetFrame = NSRect(origin: origin, size: phoneSize)
        let targetContent = NSRect(origin: .zero, size: phoneSize)
        pocketAnimationGeneration &+= 1
        let generation = pocketAnimationGeneration
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let side = pocketSide

        let showUpright = { [weak self] (fadeIn: Bool) in
            guard let self, self.pocketAnimationGeneration == generation, !self.isPocketed else { return }
            self.panel.minSize = NSSize(width: 1, height: 1)
            self.panel.maxSize = NSSize(width: 4000, height: 4000)
            self.panel.hasShadow = true
            self.model.isMirrorPocketed = false
            self.hosting?.autoresizingMask = [.width, .height]
            self.hosting?.layer?.masksToBounds = true
            let startShift: CGFloat = fadeIn ? (side == .right ? 44 : -44) : 0
            let startFrame = NSRect(
                x: targetFrame.minX + startShift,
                y: targetFrame.minY,
                width: phoneSize.width,
                height: phoneSize.height
            )
            self.panel.setFrame(startFrame, display: true, animate: false)
            self.hosting?.frame = targetContent
            self.panel.minSize = phoneSize
            self.panel.maxSize = phoneSize
            if fadeIn {
                self.panel.alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.20
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    context.allowsImplicitAnimation = true
                    self.panel.animator().setFrame(targetFrame, display: true)
                    self.panel.animator().alphaValue = 1
                }
            } else {
                self.panel.alphaValue = 1
            }
        }

        if animated && !reduceMotion {
            let exitShift: CGFloat = side == .right ? 40 : -40
            var exitFrame = panel.frame
            exitFrame.origin.x += exitShift
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.10
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(exitFrame, display: false)
                panel.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in
                    showUpright(true)
                }
            }
        } else {
            showUpright(false)
        }
    }

    /// Put the panel and phone view back to normal size/orientation before
    /// hiding, without animation.
    private func resetPocketLayout() {
        guard let phoneSize = pocketPhoneSize else { return }
        pocketPhoneSize = nil
        pocketAnimationGeneration &+= 1
        isPocketEdgeHidden = false
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1
        panel.hasShadow = true
        panel.minSize = NSSize(width: 1, height: 1)
        panel.maxSize = NSSize(width: 4000, height: 4000)
        let origin = activeScreen().map { defaultOrigin(for: phoneSize, on: $0) } ?? panel.frame.origin
        let frame = NSRect(origin: origin, size: phoneSize)
        panel.setFrame(frame, display: false, animate: false)
        hosting?.frame = NSRect(origin: .zero, size: phoneSize)
        hosting?.layer?.setAffineTransform(.identity)
        hosting?.autoresizingMask = [.width, .height]
        hosting?.layer?.masksToBounds = true
        panel.minSize = phoneSize
        panel.maxSize = phoneSize
    }

    /// Which screen edge the panel belongs to: the nearer edge by its center.
    static func pocketSide(origin: NSPoint, size: NSSize, visibleFrame: NSRect) -> SnapSide {
        origin.x + size.width / 2 <= visibleFrame.midX ? .left : .right
    }

    /// Pocketed geometry: the phone is rotated so only its inner top corner
    /// peeks out. The window frame is the rotated bounding box, shifted past
    /// the edge by `peek`; the phone view is centered inside and tilted
    /// (counterclockwise on the right edge, clockwise on the left edge).
    static func pocketLayout(
        phoneSize: NSSize,
        side: SnapSide,
        visibleFrame: NSRect,
        peek: CGFloat = pocketPeekWidth
    ) -> PocketLayout {
        let rotation = side == .right ? pocketAngleDegrees : -pocketAngleDegrees
        let radians = abs(rotation) * .pi / 180
        let width = phoneSize.width * cos(radians) + phoneSize.height * sin(radians)
        let height = phoneSize.width * sin(radians) + phoneSize.height * cos(radians)
        let x: CGFloat
        switch side {
        case .right: x = visibleFrame.maxX - peek
        case .left: x = visibleFrame.minX + peek - width
        }
        let frame = NSRect(x: x, y: visibleFrame.midY - height / 2, width: width, height: height)
        let contentFrame = NSRect(
            x: (width - phoneSize.width) / 2,
            y: (height - phoneSize.height) / 2,
            width: phoneSize.width,
            height: phoneSize.height)
        return PocketLayout(frame: frame, contentFrame: contentFrame, rotation: rotation)
    }

    /// On-screen slice of a settled pocketed window, clamped horizontally to
    /// `visibleFrame` so macOS Space switching never drags off-screen pixels
    /// across adjacent desktops.
    static func pocketClippedFrame(
        layout: PocketLayout,
        visibleFrame: NSRect
    ) -> NSRect {
        let minX = max(layout.frame.minX, visibleFrame.minX)
        let maxX = min(layout.frame.maxX, visibleFrame.maxX)
        return NSRect(
            x: minX,
            y: layout.frame.minY,
            width: max(1, maxX - minX),
            height: layout.frame.height
        )
    }

    /// Screen origin for the compact circular Apps button above the peeking
    /// top corner of the tilted pocketed phone.
    static func pocketAppsOrigin(
        phoneSize: NSSize,
        side: SnapSide,
        visibleFrame: NSRect,
        panelSize: CGFloat = pocketAppsPanelSize,
        peek: CGFloat = pocketPeekWidth
    ) -> NSPoint {
        let layout = pocketLayout(
            phoneSize: phoneSize, side: side, visibleFrame: visibleFrame, peek: peek)
        let radians = pocketAngleDegrees * .pi / 180
        let cornerY = layout.frame.midY
            - (phoneSize.width / 2) * sin(radians)
            + (phoneSize.height / 2) * cos(radians)
        let x: CGFloat
        switch side {
        case .right:
            x = visibleFrame.maxX - panelSize - 2
        case .left:
            x = visibleFrame.minX + 2
        }
        let y = min(max(cornerY + 3, visibleFrame.minY + 4), visibleFrame.maxY - panelSize - 4)
        return NSPoint(x: x, y: y)
    }

    /// True when the cursor is close to the screen edge holding the pocket wedge.
    static func isCursorNearPocketEdge(
        _ point: NSPoint,
        side: SnapSide,
        visibleFrame: NSRect,
        threshold: CGFloat = pocketEdgeRevealDistance
    ) -> Bool {
        guard point.y >= visibleFrame.minY, point.y <= visibleFrame.maxY else {
            return false
        }
        switch side {
        case .right:
            return point.x >= visibleFrame.maxX - threshold && point.x <= visibleFrame.maxX + 2
        case .left:
            return point.x <= visibleFrame.minX + threshold && point.x >= visibleFrame.minX - 2
        }
    }

    private func setPocketEdgeHidden(_ hidden: Bool, animated: Bool) {
        guard isPocketed, panel.isVisible, hidden != isPocketEdgeHidden else { return }
        guard let screen = panel.screen ?? activeScreen() else { return }
        let visible = screen.visibleFrame
        let phoneSize = pocketPhoneSize ?? panel.frame.size
        let layout = Self.pocketLayout(phoneSize: phoneSize, side: pocketSide, visibleFrame: visible)
        let clippedFrame = Self.pocketClippedFrame(layout: layout, visibleFrame: visible)
        let hiddenOriginX: CGFloat = pocketSide == .right
            ? visible.maxX
            : visible.minX - clippedFrame.width
        let hiddenFrame = NSRect(
            x: hiddenOriginX,
            y: clippedFrame.minY,
            width: clippedFrame.width,
            height: clippedFrame.height
        )
        isPocketEdgeHidden = hidden
        pocketAnimationGeneration &+= 1
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if hidden {
            cancelPocketAutoHideWork()
            pocketAppsVisible = false
            if let buttonPanel = pocketAppsPanel {
                updatePocketAppsRootView(on: buttonPanel, side: pocketSide)
                buttonPanel.ignoresMouseEvents = true
                buttonPanel.alphaValue = 0
            }
            panel.ignoresMouseEvents = true
            if animated && !reduceMotion {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
                    context.allowsImplicitAnimation = true
                    panel.animator().setFrame(hiddenFrame, display: false)
                    panel.animator().alphaValue = 0
                }
            } else {
                panel.setFrame(hiddenFrame, display: false, animate: false)
                panel.alphaValue = 0
            }
        } else {
            panel.ignoresMouseEvents = false
            pocketAppsPanel?.ignoresMouseEvents = false
            pocketAppsPanel?.alphaValue = 1
            if animated && !reduceMotion {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    context.allowsImplicitAnimation = true
                    panel.animator().setFrame(clippedFrame, display: true)
                    panel.animator().alphaValue = 1
                }
            } else {
                panel.setFrame(clippedFrame, display: true, animate: false)
                panel.alphaValue = 1
            }
            PersistentLogStore.shared.log(
                "mirror · pocket edge revealed side=\(pocketSide == .left ? "left" : "right")")
        }
    }

    private func showPocketAppsButton(
        phoneSize: NSSize,
        side: SnapSide,
        visibleFrame: NSRect
    ) {
        let size = Self.pocketAppsPanelSize
        let buttonPanel = pocketAppsPanel ?? makePocketAppsPanel(size: size)
        pocketAppsPanel = buttonPanel
        buttonPanel.alphaValue = 1
        buttonPanel.ignoresMouseEvents = false
        updatePocketAppsRootView(on: buttonPanel, side: side)
        buttonPanel.level = panel.level
        let origin = Self.pocketAppsOrigin(
            phoneSize: phoneSize, side: side, visibleFrame: visibleFrame, panelSize: size)
        buttonPanel.setFrame(NSRect(origin: origin, size: NSSize(width: size, height: size)), display: true)
        buttonPanel.orderFrontRegardless()
        installPocketMouseMonitor()
    }

    private func installPocketMouseMonitor() {
        guard pocketMouseMonitor == nil else { return }
        pocketMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updatePocketHoverFromCursor()
            }
        }
    }

    private func removePocketMouseMonitor() {
        if let pocketMouseMonitor {
            NSEvent.removeMonitor(pocketMouseMonitor)
            self.pocketMouseMonitor = nil
        }
    }

    private func updatePocketHoverFromCursor() {
        guard isPocketed, panel.isVisible else { return }
        let mouse = NSEvent.mouseLocation
        let screen = panel.screen ?? activeScreen()
        let nearEdge = screen.map {
            Self.isCursorNearPocketEdge(mouse, side: pocketSide, visibleFrame: $0.visibleFrame)
        } ?? false
        if isPocketEdgeHidden {
            if nearEdge {
                setPocketEdgeHidden(false, animated: true)
                cancelPocketAutoHideWork()
            }
            return
        }
        let overEdge = panel.frame.contains(mouse)
        let overButton = pocketAppsPanel?.frame.contains(mouse) ?? false
        isHovering = overEdge
        if overEdge || overButton {
            cancelPocketAutoHideWork()
            revealPocketAppsButton()
        } else {
            schedulePocketAppsHideIfNeeded()
            if nearEdge || isHoveringPocketApps || isPocketAppsPopoverOpen {
                cancelPocketAutoHideWork()
            } else if pocketAutoHideWork == nil {
                schedulePocketAutoHideIfNeeded()
            }
        }
    }

    private func updatePocketAppsRootView(on buttonPanel: NSPanel, side: SnapSide) {
        let root = MirrorPocketAppsButton(
            model: model,
            side: side,
            isRevealed: pocketAppsVisible,
            onHoverChanged: { [weak self] hovering in
                guard let self else { return }
                self.isHoveringPocketApps = hovering
                if hovering {
                    self.cancelPocketAutoHideWork()
                    self.revealPocketAppsButton()
                } else {
                    self.schedulePocketAppsHideIfNeeded()
                    self.schedulePocketAutoHideIfNeeded()
                }
            },
            onPopoverChanged: { [weak self] open in
                guard let self else { return }
                self.isPocketAppsPopoverOpen = open
                if open {
                    self.cancelPocketAutoHideWork()
                } else {
                    self.schedulePocketAppsHideIfNeeded()
                    self.schedulePocketAutoHideIfNeeded()
                }
            },
            onPick: { [weak self] package in
                self?.openAppFromPocket(package)
            }
        )
        if let host = buttonPanel.contentView as? NSHostingView<MirrorPocketAppsButton> {
            host.rootView = root
        } else {
            buttonPanel.contentView = NSHostingView(rootView: root)
        }
    }

    private func revealPocketAppsButton() {
        guard isPocketed, !pocketAppsVisible, let buttonPanel = pocketAppsPanel else { return }
        pocketAppsVisible = true
        updatePocketAppsRootView(on: buttonPanel, side: pocketSide)
    }

    private func schedulePocketAppsHideIfNeeded() {
        guard isPocketed, pocketAppsVisible,
              !isHovering, !isHoveringPocketApps, !isPocketAppsPopoverOpen,
              let buttonPanel = pocketAppsPanel else { return }
        pocketAppsVisible = false
        updatePocketAppsRootView(on: buttonPanel, side: pocketSide)
    }

    private func makePocketAppsPanel(size: CGFloat) -> NSPanel {
        let buttonPanel = MirrorPanel(
            contentRect: NSRect(x: 0, y: 0, width: size, height: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        buttonPanel.isOpaque = false
        buttonPanel.backgroundColor = .clear
        buttonPanel.hasShadow = false
        buttonPanel.hidesOnDeactivate = false
        buttonPanel.isReleasedWhenClosed = false
        buttonPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        buttonPanel.level = panel.level
        return buttonPanel
    }

    private func hidePocketAppsButton() {
        removePocketMouseMonitor()
        pocketAppsVisible = false
        isHoveringPocketApps = false
        isPocketAppsPopoverOpen = false
        pocketAppsPanel?.orderOut(nil)
    }

    private func openAppFromPocket(_ package: String) {
        hidePocketAppsButton()
        if isPocketed {
            // The picked app starts below; do not relaunch the old pocket app.
            cancelPocketReleaseWork()
            isPocketSoftReleased = false
            isPocketHardReleased = false
        }
        switchMirrorMode(to: package)
        if isPocketed {
            setPocketed(false, animated: true)
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate()
        PersistentLogStore.shared.log("mirror · pocket open app=\(package)")
    }

    /// Queries the live resumed activity over ADB (CB07 telemetry can be
    /// stale or nil) and promotes a non-launcher foreground app to single-app mode.
    private func popOutCurrentApp() {
        guard let serial = model.endpoint?.address, model.isAdbConnected else {
            if let pkg = MirrorTarget.resolve(foreground: model.phoneForegroundApp, previous: nil) {
                PersistentLogStore.shared.log("mirror · cmd-ctrl-a -> single-app \(pkg)")
                switchMirrorMode(to: pkg)
            } else {
                PersistentLogStore.shared.log("mirror · cmd-ctrl-a skipped (no adb/foreground app)")
            }
            return
        }
        let adb = model.adb
        Task { @MainActor [weak self] in
            let output = try? await adb.shell(
                ["dumpsys activity activities | grep -E 'topResumedActivity|mResumedActivity|ResumedActivity'"],
                serial: serial)
            guard let self, !self.isSingleAppMode, !self.isPocketed, self.panel.isVisible else { return }
            let livePkg = output.flatMap(MirrorTarget.foregroundPackage(fromDumpsys:))
            if let pkg = livePkg ?? MirrorTarget.resolve(
                foreground: self.model.phoneForegroundApp, previous: nil) {
                PersistentLogStore.shared.log("mirror · cmd-ctrl-a -> single-app \(pkg)")
                self.switchMirrorMode(to: pkg)
            } else {
                PersistentLogStore.shared.log("mirror · cmd-ctrl-a skipped (no foreground app)")
            }
        }
    }

    /// Switch live mirror between normal full-display (`nil`) and single-app mode.
    private func switchMirrorMode(to targetPackage: String?) {
        appIconTask?.cancel()
        appIconTask = nil
        if let targetPackage, model.isMirrorDockIconEnabled {
            applySingleAppDockIcon(package: targetPackage)
        } else {
            hideDockIcon()
        }
        let current = session.singleAppPackage ?? session.requestedSingleAppPackage
        guard current != targetPackage else { return }
        session.stop()
        startMirrorWhenReady(package: targetPackage)
    }

    /// Starts a full or single-app mirror once ADB is connected and scrcpy
    /// is located. Idle always-on pocket launches reach the first start with
    /// neither, so wait for ADB and let `prepareIfNeeded` locate scrcpy.
    private func startMirrorWhenReady(package: String?) {
        guard panel.isVisible else {
            pendingMirrorStart = false
            pendingMirrorStartPackage = nil
            return
        }
        session.requestedSingleAppPackage = package
        guard model.isAdbConnected else {
            pendingMirrorStart = true
            pendingMirrorStartPackage = package
            model.enableAdb()
            observePendingAdbStart()
            return
        }
        pendingMirrorStart = false
        pendingMirrorStartPackage = nil
        session.startWhenReady = true
        session.prepareIfNeeded()
        switch session.phase {
        case .idle, .failed:
            session.start()
        default:
            break
        }
    }

    private func observePendingAdbStart() {
        guard !isObservingPendingAdb else { return }
        isObservingPendingAdb = true
        withObservationTracking {
            _ = model.isAdbConnected
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingPendingAdb = false
                guard self.pendingMirrorStart else { return }
                if self.model.isAdbConnected {
                    let package = self.pendingMirrorStartPackage
                    self.pendingMirrorStart = false
                    self.pendingMirrorStartPackage = nil
                    self.startMirrorWhenReady(package: package)
                } else {
                    self.observePendingAdbStart()
                }
            }
        }
    }

    /// Edge origin (24pt margin, vertically centered) for a snap side,
    /// clamped inside the visible frame on narrow displays.
    static func snapOrigin(size: NSSize, side: SnapSide, visibleFrame: NSRect) -> NSPoint {
        let margin: CGFloat = 24
        let x: CGFloat
        switch side {
        case .right: x = max(visibleFrame.minX, visibleFrame.maxX - size.width - margin)
        case .left: x = min(visibleFrame.minX + margin, max(visibleFrame.minX, visibleFrame.maxX - size.width))
        }
        return NSPoint(x: x, y: visibleFrame.midY - size.height / 2)
    }

    /// Toggle rule: snapped right -> left, snapped left -> right, anywhere
    /// else (user-moved) -> left. X edge only: a vertical-only shift (e.g.
    /// after resize) keeps toggle state instead of falling through to left.
    static func nextSnapSide(currentOrigin: NSPoint, size: NSSize, visibleFrame: NSRect) -> SnapSide {
        func isAt(_ side: SnapSide) -> Bool {
            let snapped = snapOrigin(size: size, side: side, visibleFrame: visibleFrame)
            return abs(snapped.x - currentOrigin.x) <= 1
        }
        if isAt(.right), !isAt(.left) { return .left }
        if isAt(.left), !isAt(.right) { return .right }
        return .left
    }

    /// ⌘Esc: with "Always on pocket mode" on, immediately hard-releases
    /// scrcpy and returns the panel to the pocket wedge instead of removing it.
    /// Otherwise closes and hides the mirror window.
    private func closeMirrorByShortcut() {
        guard model.isMirrorPocketAlwaysEnabled else {
            hide()
            return
        }
        if !isPocketed {
            setPocketed(true)
        }
        cancelPocketReleaseWork()
        isPocketSoftReleased = false
        isPocketHardReleased = true
        session.stop()
        PersistentLogStore.shared.log("mirror · cmd-esc -> pocket + hard-release")
    }

    func hide() {
        hideWithoutStopping()
        session.stop()
    }

    /// Shared teardown for hide, quit, and window close paths.
    private func resetPresentationState() {
        cancelHoverState()
        cancelAutoPocketWork()
        cancelPocketAutoHideWork()
        cancelPocketReleaseWork()
        isPocketEdgeHidden = false
        isPocketSoftReleased = false
        isPocketHardReleased = false
        pocketSingleAppPackage = nil
        pendingMirrorStart = false
        pendingMirrorStartPackage = nil
        pendingPocketOnPresent = false
        hidePocketAppsButton()
        removeInputMonitors()
        usagePanel.hide()
        panelState.isQuickSettingsOpen = false
        isPocketed = false
        model.isMirrorPocketed = false
        panel.ignoresMouseEvents = false
        resetPocketLayout()
        appIconTask?.cancel()
        appIconTask = nil
        hideDockIcon()
    }

    private func hideWithoutStopping() {
        resetPresentationState()
        shadeOpen = false
        quickSettingsOpen = false
        shadeOpenedAt = nil
        panel.orderOut(nil)
    }

    /// Dock icon for single-app mode (opt-in): the mirrored app's icon
    /// only — the AdbBle icon must never appear. Stay accessory (no Dock
    /// icon) until that icon is ready; going regular first, or restoring
    /// the bundle icon, flashes the AdbBle icon, and a failed fetch would
    /// leave it up for the whole session.
    private func applySingleAppDockIcon(package: String) {
        appIconTask?.cancel()
        appIconTask = nil
        if let icon = IconCache.shared.cachedAppIconImage(
            for: CborCodec.appHash16(package)) {
            applyDockIcon(icon)
        } else {
            hideDockIcon()
            appIconTask = Task { @MainActor [weak self] in
                guard let self else { return }
                guard let icon = await self.model.loadMirrorAppIcon(package: package)
                else { return }
                guard !Task.isCancelled, self.model.isMirrorDockIconEnabled,
                      self.session.requestedSingleAppPackage == package else { return }
                self.applyDockIcon(icon)
            }
        }
    }

    /// Show `icon` in the Dock. Icon is set before going regular, so the
    /// AdbBle bundle icon is never the visible Dock icon.
    private func applyDockIcon(_ icon: NSImage) {
        NSApp.applicationIconImage = icon
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    /// Menu-bar only: drop the Dock icon first, then reset the (now
    /// invisible) application icon so no mirrored-app icon lingers.
    private func hideDockIcon() {
        // Do not drop the Dock icon while another titled window (Settings) is open.
        let hasOtherTitledWindow = NSApp.windows.contains {
            $0.isVisible && $0 !== panel && $0.styleMask.contains(.titled)
        }
        if NSApp.activationPolicy() != .accessory, !hasOtherTitledWindow {
            NSApp.setActivationPolicy(.accessory)
        }
        if let defaultAppIcon {
            NSApp.applicationIconImage = defaultAppIcon
        }
    }

    /// App quit: stop the mirror first, then hide (no second stop).
    func shutdown() {
        resetPresentationState()
        session.stop()
        panel.orderOut(nil)
    }

    private func handleHover(_ inside: Bool) {
        guard !isPocketed else {
            isHovering = inside
            if inside {
                cancelPocketAutoHideWork()
                revealPocketAppsButton()
            } else {
                schedulePocketAppsHideIfNeeded()
                schedulePocketAutoHideIfNeeded()
            }
            return
        }
        hoverWork?.cancel()
        hoverWork = nil
        if !inside {
            isHovering = false
            if session.singleAppPackage != nil {
                session.detachSingleAppKeyboard()
            }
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
            if session.phase == .live && !isPocketed && session.singleAppPackage == nil
                && model.isGattConnected && model.isMirrorScreenOffEnabled {
                session.setDisplayPower(on: false)
            }
            return
        }

        isHovering = true
        guard model.isMirrorHoverFocusEnabled else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isHovering, !self.isPocketed,
                  self.model.isMirrorHoverFocusEnabled, self.panel.isVisible else { return }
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
        guard !isSingleAppMode else { return }
        if model.phoneScreenStateKnown && !model.isPhoneScreenOn {
            session.wakeDevice()
            if model.isGattConnected && model.isMirrorScreenOffEnabled {
                session.setDisplayPower(on: false, after: 0.30)
            }
        }
    }

    private func observeAutoPocket() {
        guard !isObservingAutoPocket else { return }
        isObservingAutoPocket = true
        withObservationTracking {
            _ = model.isGattConnected
            _ = model.phoneScreenStateKnown
            _ = model.isPhoneScreenOn
            _ = model.isMirrorAutoPocketEnabled
            _ = model.mirrorAutoPocketDelay
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingAutoPocket = false
                self.scheduleAutoPocketIfNeeded()
                self.observeAutoPocket()
            }
        }
    }

    private func cancelAutoPocketWork() {
        autoPocketWork?.cancel()
        autoPocketWork = nil
    }

    private func cancelPocketAutoHideWork() {
        pocketAutoHideWork?.cancel()
        pocketAutoHideWork = nil
    }

    private func schedulePocketAutoHideIfNeeded() {
        cancelPocketAutoHideWork()
        guard panel.isVisible, isPocketed, !isPocketEdgeHidden,
              model.isMirrorPocketAutoHideEnabled,
              !isHovering, !isHoveringPocketApps, !isPocketAppsPopoverOpen else { return }
        if let screen = panel.screen ?? activeScreen(),
           Self.isCursorNearPocketEdge(
               NSEvent.mouseLocation, side: pocketSide, visibleFrame: screen.visibleFrame) {
            return
        }
        let delay = TimeInterval(model.mirrorPocketAutoHideDelay)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pocketAutoHideWork = nil
            guard self.panel.isVisible, self.isPocketed, !self.isPocketEdgeHidden,
                  self.model.isMirrorPocketAutoHideEnabled,
                  !self.isHovering, !self.isHoveringPocketApps,
                  !self.isPocketAppsPopoverOpen else { return }
            if let screen = self.panel.screen ?? self.activeScreen(),
               Self.isCursorNearPocketEdge(
                   NSEvent.mouseLocation, side: self.pocketSide, visibleFrame: screen.visibleFrame) {
                return
            }
            self.setPocketEdgeHidden(true, animated: true)
            PersistentLogStore.shared.log(
                "mirror · pocket auto-hid after \(Int(delay))s idle")
        }
        pocketAutoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelPocketReleaseWork() {
        pocketReleaseWork?.cancel()
        pocketReleaseWork = nil
    }

    private func schedulePocketReleaseIfNeeded() {
        cancelPocketReleaseWork()
        isPocketSoftReleased = false
        isPocketHardReleased = false
        guard panel.isVisible, isPocketed else { return }
        let singleApp = pocketSingleAppPackage
        // Immediate soft release: phone screen & soft keyboard stay usable right away.
        isPocketSoftReleased = true
        if singleApp == nil {
            session.setDisplayPower(on: true)
            session.setSoftKeyboardVisible(true)
        }
        // Hard release after 15 s: stop scrcpy (and close the single app via
        // `destroyContentOnClose`) while keeping the quiet pocket wedge ready
        // to relaunch the same app or full mirror on unpocket.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pocketReleaseWork = nil
            guard self.panel.isVisible, self.isPocketed else { return }
            self.isPocketHardReleased = true
            self.isPocketSoftReleased = false
            self.session.stop()
            PersistentLogStore.shared.log(
                "mirror · pocket hard-released \(singleApp ?? "mirror") after \(Int(Self.pocketHardReleaseDelay))s")
        }
        pocketReleaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pocketHardReleaseDelay, execute: work)
    }

    // Flow: asleep for the auto-pocket delay (15 s default) -> pocket (soft
    // release immediate) -> 15 s -> hard release. Wake never pockets.
    private func scheduleAutoPocketIfNeeded() {
        cancelAutoPocketWork()
        guard panel.isVisible, !isPocketed, model.isMirrorAutoPocketEnabled,
              model.isGattConnected, model.phoneScreenStateKnown,
              !model.isPhoneScreenOn else { return }
        let delay = TimeInterval(model.mirrorAutoPocketDelay)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.autoPocketWork = nil
            guard self.panel.isVisible, !self.isPocketed,
                  self.model.isMirrorAutoPocketEnabled, self.model.isGattConnected,
                  self.model.phoneScreenStateKnown, !self.model.isPhoneScreenOn else { return }
            self.setPocketed(true)
            PersistentLogStore.shared.log(
                "mirror · auto pocket after \(Int(delay))s asleep")
        }
        autoPocketWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func observeMirrorSettings() {
        withObservationTracking {
            _ = model.isMirrorAlwaysOnTop
            _ = model.mirrorSizeRaw
            _ = model.isMirrorDockIconEnabled
            _ = model.isMirrorPocketAutoHideEnabled
            _ = model.mirrorPocketAutoHideDelay
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.panel.level = self.model.isMirrorAlwaysOnTop ? .floating : .normal
                self.pocketAppsPanel?.level = self.panel.level
                if self.panel.isVisible {
                    await self.fitToDevice(animated: !self.isPocketed)
                }
                if self.isPocketed {
                    if self.model.isMirrorPocketAutoHideEnabled {
                        self.schedulePocketAutoHideIfNeeded()
                    } else {
                        self.cancelPocketAutoHideWork()
                        if self.isPocketEdgeHidden {
                            self.setPocketEdgeHidden(false, animated: true)
                        }
                    }
                }
                // Dock icon toggled live: off drops it now; on (re)shows
                // the single-app target's icon, full mirror stays bare.
                if !self.model.isMirrorDockIconEnabled {
                    self.appIconTask?.cancel()
                    self.appIconTask = nil
                    self.hideDockIcon()
                } else if self.panel.isVisible,
                          let package = self.session.singleAppPackage
                              ?? self.session.requestedSingleAppPackage {
                    self.applySingleAppDockIcon(package: package)
                }
                self.observeMirrorSettings()
            }
        }
    }
}

extension MirrorPanelController: NSWindowDelegate {
    /// Wake sleeping phone when mirror gains focus (covers click-to-focus mode).
    func windowDidBecomeKey(_ notification: Notification) {
        guard !isPocketed else { return }
        wakePhoneIfAsleep()
    }

    func windowDidResignKey(_ notification: Notification) {
        if session.singleAppPackage != nil {
            session.detachSingleAppKeyboard()
            return
        }
        // Usage sheet taking key or pocket mode must not power the phone screen off.
        guard !usagePanel.isVisible, !isPocketed else { return }
        if session.phase == .live && model.isGattConnected && model.isMirrorScreenOffEnabled {
            session.setDisplayPower(on: false)
        }
    }

    /// Any close path must still stop scrcpy + monitors.
    func windowWillClose(_ notification: Notification) {
        resetPresentationState()
        session.stop()
    }
}

/// Borderless panel that can become key.
final class MirrorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Hosts the SwiftUI content and owns the AppKit seam SwiftUI cannot give
/// us: the ⌘R key equivalent (Esc/⌥W/⌘Esc live in the panel key monitor).
final class MirrorHostingView: NSHostingView<MirrorWindowView> {
    var onRestart: (() -> Void)?
    var onRestartChordMatches: ((NSEvent) -> Bool)?
    var onHoverChanged: ((Bool) -> Void)?
    /// Three-finger tap on the trackpad: toggle pocket mode.
    var onThreeFingerTap: (() -> Void)?
    /// Single click on the top edge: toggle the snapped side.
    var onTopEdgeTap: (() -> Void)?
    /// Two-finger tap-or-hold: Android long-press at this view point.
    var onTwoFingerHold: ((NSPoint) -> Void)?
    /// Two-finger swipe: average normalized travel (dx < 0 = left, dy > 0 = up)
    /// and whether the gesture began in the top glass bezel strip.
    var onTwoFingerSwipe: ((CGFloat, CGFloat, Bool) -> Void)?
    var onDragMoved: (() -> Void)?
    private var hoverTrackingArea: NSTrackingArea?
    var isDragging: Bool { dragStart != nil }


    required init(rootView: MirrorWindowView) {
        super.init(rootView: rootView)
        allowedTouchTypes = [.indirect]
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
    private var dragMoved = false
    private var dragStartedOnTopEdge = false

    func isFrameStripPoint(_ point: NSPoint) -> Bool {
        isFrameStrip(point)
    }

    private func isFrameStrip(_ point: NSPoint) -> Bool {
        point.x < 12 || point.y < 12 || point.x > bounds.width - 12 || point.y > bounds.height - 12
    }

    private func isTopEdge(_ point: NSPoint) -> Bool {
        isFlipped ? point.y <= 12 : point.y >= bounds.height - 12
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isFrameStrip(point) ? self : super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard isFrameStrip(point) else {
            dragStart = nil
            windowStartOrigin = nil
            dragMoved = false
            dragStartedOnTopEdge = false
            return
        }
        dragStart = NSEvent.mouseLocation
        windowStartOrigin = window?.frame.origin
        dragMoved = false
        dragStartedOnTopEdge = isTopEdge(point)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart, let windowStartOrigin, let window else { return }
        dragMoved = true
        let current = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(
            x: windowStartOrigin.x + current.x - dragStart.x,
            y: windowStartOrigin.y + current.y - dragStart.y
        ))
        onDragMoved?()
    }

    override func mouseUp(with event: NSEvent) {
        if dragStart != nil, !dragMoved, dragStartedOnTopEdge {
            onTopEdgeTap?()
        }
        dragStart = nil
        windowStartOrigin = nil
        dragMoved = false
        dragStartedOnTopEdge = false
    }

    // MARK: - Trackpad finger gestures

    // Indirect NSTouch tracking (`allowedTouchTypes = [.indirect]`):
    // NSClickGestureRecognizer defaults to `.direct` (Touch Bar) and left
    // mouse button, so it never saw trackpad 3-finger taps and fired 2-finger
    // handlers on 1-finger clicks. Two-finger taps are also handled via
    // `rightMouseDown` in `MirrorPanelController` (macOS secondary click).
    private var touchGestureState = MirrorTouchGestureState()
    private var twoFingerHoldTimer: DispatchWorkItem?
    private var touchStartedInTopStrip = false

    func cancelTwoFingerHold() {
        twoFingerHoldTimer?.cancel()
        twoFingerHoldTimer = nil
        touchGestureState.cancelHold()
    }

    func cancelTopStripSwipe() {
        touchStartedInTopStrip = false
    }

    override func touchesBegan(with event: NSEvent) {
        if touchGestureState.peakCount == 0, let window {
            let mouse = NSEvent.mouseLocation
            touchStartedInTopStrip = window.frame.contains(mouse)
                && MirrorPanelController.isInTopGestureBand(
                    screenY: mouse.y,
                    panelMaxY: window.frame.maxY
                )
        }
        handleTouchEvent(event)
        super.touchesBegan(with: event)
    }

    override func touchesMoved(with event: NSEvent) {
        handleTouchEvent(event)
        super.touchesMoved(with: event)
    }

    override func touchesEnded(with event: NSEvent) {
        handleTouchEvent(event)
        super.touchesEnded(with: event)
    }

    override func touchesCancelled(with event: NSEvent) {
        cancelTwoFingerHold()
        touchStartedInTopStrip = false
        touchGestureState.reset()
        super.touchesCancelled(with: event)
    }

    private func handleTouchEvent(_ event: NSEvent) {
        let touching = event.touches(matching: .touching, in: self).map {
            MirrorTouchGestureState.TouchSample(
                id: ObjectIdentifier($0.identity),
                position: $0.normalizedPosition
            )
        }
        let startedInTopStrip = touchStartedInTopStrip
        let result = touchGestureState.update(touching: touching, at: event.timestamp)
        if touching.isEmpty {
            touchStartedInTopStrip = false
        }
        switch result.hold {
        case .arm:
            armTwoFingerHoldTimer()
        case .cancel:
            twoFingerHoldTimer?.cancel()
            twoFingerHoldTimer = nil
        case .none:
            break
        }
        if let event = result.event {
            switch event {
            case .threeFingerTap:
                onThreeFingerTap?()
            case .twoFingerSwipe(let dx, let dy):
                onTwoFingerSwipe?(dx, dy, startedInTopStrip)
            }
        }
    }

    private func armTwoFingerHoldTimer() {
        twoFingerHoldTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let window = self.window else { return }
            self.touchGestureState.markHoldFired()
            self.twoFingerHoldTimer = nil
            let point = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            self.onTwoFingerHold?(point)
        }
        twoFingerHoldTimer = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + MirrorTouchGestureState.holdDuration,
            execute: work
        )
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let onRestartChordMatches, onRestartChordMatches(event) {
            onRestart?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
