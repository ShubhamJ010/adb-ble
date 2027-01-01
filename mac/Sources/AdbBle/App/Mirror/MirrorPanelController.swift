import AppKit
import Carbon
import SwiftUI

final class MirrorPanelController: NSObject {
    static let size = NSSize(width: 300, height: 540)

    let panel: MirrorPanel
    let session: MirrorSession
    let model: AppModel
    let usagePanel: MirrorUsagePanelController
    let panelState = MirrorPanelState()
    weak var hosting: MirrorHostingView?
    var isObservingShortcuts = false
    var lastRegisteredCloseChord: ShortcutChord?
    var lastRegisteredRecordingState: Bool?
    /// App that was frontmost before hover-focus activated the mirror, restored on exit.
    var previousApp: NSRunningApplication?
    var hoverWork: DispatchWorkItem?
    var isHovering = false
    var hasUserMoved = false
    var isObservingSession = false
    var isObservingVideoSize = false
    /// Last orientation the panel was fitted to; resize only on a flip, so
    /// mid-orientation size jitter (split-screen, fold) cannot thrash it.
    var lastLandscape: Bool?
    /// Pending rotation resize, fired after the blur-in ramps up.
    var rotateResizeTask: Task<Void, Never>?
    /// Monotonic counter so an older resize completion cannot clear a newer flip.
    var rotateGeneration = 0
    var resignObserver: NSObjectProtocol?
    var onReadyToShow: (() -> Void)?
    var onOpenMirrorSettings: (() -> Void)?
    /// Local scroll monitor: every trackpad scroll over the panel becomes a
    /// phone scroll. Installed while shown, removed on hide/quit.
    var scrollMonitor: Any?
    /// Local mouse monitor: click/drag over the video becomes a phone
    /// finger down/move/up on the same control channel.
    var mouseMonitor: Any?
    /// Current drag position (nil = no drag in progress).
    var dragUnitPoint: CGPoint?
    /// Local key monitor: the Mac keyboard types into the phone.
    var keyMonitor: Any?
    /// Local system-defined monitor: Mac media keys (volume/brightness/
    /// mute/power) drive the phone while the panel shows.
    var mediaKeyMonitor: Any?
    /// ⌃⌘P power press is down on the phone (tap = toggle, hold = power menu).
    var powerDown = false
    /// Side the panel snaps to on spawn/top-edge tap (default right edge).
    var snapSide: SnapSide = .right
    /// Pocket mode: the tilted phone hides past the screen edge on
    /// `pocketSide`, leaving only a corner wedge visible.
    var isPocketed = false
    var pocketSide: SnapSide = .right
    /// Real phone-content size while pocketed (the panel frame is the larger
    /// rotated bounding box, so it cannot be read from `panel.frame`).
    var pocketPhoneSize: NSSize?
    /// Invalidates stale pocket animation completions.
    var pocketAnimationGeneration = 0
    /// Depth of the visible corner wedge and phone tilt while pocketed.
    static let pocketPeekWidth: CGFloat = 48
    static let pocketAngleDegrees: CGFloat = 15
    /// Cursor distance from the pocketed screen edge that reveals a hidden wedge.
    static let pocketEdgeRevealDistance: CGFloat = 12
    /// Extra inward window width in pocket mode that holds the edge-attached
    /// Apps tab while it blooms out of the mirror edge.
    static let pocketEdgeTabReach: CGFloat = 52
    /// Revealed circle size for the edge tab.
    static let pocketEdgeTabSize: CGFloat = 44
    /// How far the tab overlaps the mirror corner so it reads as one piece.
    static let pocketEdgeTabGrip: CGFloat = 6
    /// Corner radius of the pocket mirror glass matching `MirrorWindowView.shape`.
    static let pocketMirrorCornerRadius: CGFloat = 22
    /// How far the tab center sits outward from the wedge's sharp top corner,
    /// keeping `pocketEdgeTabGrip` overlap with the rounded mirror corner.
    static var pocketEdgeTabCornerOutset: CGFloat {
        let radius = pocketEdgeTabSize / 2
        let cornerInset = pocketMirrorCornerRadius * (sqrt(2) - 1)
        return max(0, radius - pocketEdgeTabGrip - cornerInset)
    }
    /// Invisible hit padding around the tab glass.
    static let pocketEdgeTabHitPadding: CGFloat = 6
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
    var pendingPocketOnPresent = false
    /// Single-app package captured on pocket so hard-release reopen
    /// relaunches only that app, never the whole mirror.
    var pocketSingleAppPackage: String?
    var pocketAppsVisible = false
    var isHoveringPocketApps = false
    var isPocketAppsPopoverOpen = false
    var pocketMouseMonitor: Any?
    var autoPocketWork: DispatchWorkItem?
    var pocketAutoHideWork: DispatchWorkItem?
    var pocketReleaseWork: DispatchWorkItem?
    var isPocketEdgeHidden = false
    var isPocketSoftReleased = false
    var isPocketHardReleased = false
    var isObservingAutoPocket = false
    /// Pending mirror start from an idle/hard-released pocket while ADB is
    /// still connecting. Cleared when hidden or pocketed again.
    var pendingMirrorStart = false
    var pendingMirrorStartPackage: String?
    var isObservingPendingAdb = false

    var shadeOpen = false
    /// Timestamp of ⌥E shade open; E within 1s expands quick tiles.
    var shadeOpenedAt: Date?
    /// True once quick tiles opened for this shade session (E latches once).
    var quickSettingsOpen = false

    var quitHotKey: EventHotKeyRef?
    var quitHotKeyHandler: EventHandlerRef?
    /// Bundle icon restored (invisibly, while accessory) when the mirror closes.
    let defaultAppIcon = NSImage(named: NSImage.applicationIconName)
    /// Fetches the mirrored app's icon for the Dock while single-app mode runs.
    var appIconTask: Task<Void, Never>?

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
        panel.level = model.settings.isMirrorAlwaysOnTop ? .floating : .normal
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
        hosting.canAcceptImageDrop = { [weak self] in
            guard let self else { return false }
            return self.session.phase == .live && !self.isPocketed
        }
        hosting.onImageDropped = { [weak self] data, mime in
            self?.session.pasteImage(data, mimeType: mime)
        }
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

    deinit {
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }

    static let singleAppStatusBarHeight: CGFloat = 22

    var lastLongPressAt: Date = .distantPast

}
