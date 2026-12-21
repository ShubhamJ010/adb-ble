import AppKit
import Carbon.HIToolbox
import QuartzCore
import SwiftUI

private let spotlightHotKeySignature: OSType = 0x5350_4C43 // "SPLC"
private let spotlightHotKeyID: UInt32 = 1

/// Borderless, non-activating panel that can still become key so the search
/// capsule takes typing. Key navigation (Esc, Return, Up/Down) is intercepted
/// ahead of the field editor, the same pattern Whisk and MacClipboard use.
final class SpotlightClipPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKeyDown?(event) == true { return }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// Owns the Spotlight-style clipboard panel and its ⌃⌘V global hotkey.
final class SpotlightClipboardController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let state = SpotlightClipboardState()
    private let panel: SpotlightClipPanel
    private var canvasHeight: CGFloat = 700
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var menuTrackingCount = 0
    private var menuObservers: [NSObjectProtocol] = []
    private var dragMonitor: Any?
    private var dragStartScreen: NSPoint?
    private var dragStartOrigin: NSPoint?
    private var isDraggingPanel = false
    private var resizeDepth = 0
    private let originXKey = "spotlightClipboard.originX"
    private let originTopYKey = "spotlightClipboard.originTopY"

    init(model: AppModel) {
        self.model = model
        self.panel = SpotlightClipPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: SpotlightClipLayout.canvasWidth,
                height: canvasHeight
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        configurePanel()
        installView()
        observeMenuTracking()
        installDragMonitor()
        registerHotKey()
    }

    deinit {
        if let dragMonitor {
            NSEvent.removeMonitor(dragMonitor)
        }
        for observer in menuObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let hotKeyHandler {
            RemoveEventHandler(hotKeyHandler)
        }
    }

    /// The ellipsis menu is a system NSMenu: taking key while it tracks must
    /// not count as clicking away, and the panel takes key back when it ends.
    private func observeMenuTracking() {
        let center = NotificationCenter.default
        menuObservers.append(
            center.addObserver(
                forName: NSMenu.didBeginTrackingNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.menuTrackingCount += 1
            }
        )
        menuObservers.append(
            center.addObserver(
                forName: NSMenu.didEndTrackingNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.menuTrackingCount = max(0, self.menuTrackingCount - 1)
                if self.menuTrackingCount == 0, self.panel.isVisible, !self.panel.isKeyWindow {
                    self.panel.makeKey()
                }
            }
        )
    }

    private func configurePanel() {
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovable = true
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.delegate = self
        panel.onKeyDown = { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }
        panel.onCancel = { [weak self] in
            self?.hide()
        }
    }

    /// Tracks window dragging before NSTextView's field-editor loop can swallow
    /// `leftMouseDragged` events, and moves the panel directly via `setFrameOrigin`.
    private func installDragMonitor() {
        dragMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            switch event.type {
            case .leftMouseDown:
                guard event.window === self.panel,
                      self.canStartDrag(at: event.locationInWindow) else {
                    self.dragStartScreen = nil
                    self.dragStartOrigin = nil
                    self.isDraggingPanel = false
                    return event
                }
                self.dragStartScreen = NSEvent.mouseLocation
                self.dragStartOrigin = self.panel.frame.origin
                self.isDraggingPanel = false
                return event
            case .leftMouseDragged:
                guard let start = self.dragStartScreen,
                      let origin = self.dragStartOrigin else { return event }
                let now = NSEvent.mouseLocation
                let dx = now.x - start.x
                let dy = now.y - start.y
                if self.isDraggingPanel || hypot(dx, dy) >= 4 {
                    self.isDraggingPanel = true
                    self.panel.setFrameOrigin(
                        NSPoint(x: (origin.x + dx).rounded(), y: (origin.y + dy).rounded())
                    )
                    return nil
                }
                return event
            case .leftMouseUp:
                let wasDragging = self.isDraggingPanel
                self.dragStartScreen = nil
                self.dragStartOrigin = nil
                self.isDraggingPanel = false
                return wasDragging ? nil : event
            default:
                return event
            }
        }
    }

    private func canStartDrag(at point: NSPoint) -> Bool {
        let headerTop = panel.frame.height - SpotlightClipLayout.topBleed
        let headerBottom = headerTop - SpotlightClipLayout.headerHeight
        let headerLeft = SpotlightClipLayout.horizontalBleed
        let headerRight = headerLeft + SpotlightClipLayout.contentWidth

        if point.y >= headerBottom, point.y <= headerTop,
           point.x >= headerLeft, point.x <= headerRight {
            // Keep trailing clear button and ellipsis menu clickable.
            return point.x <= headerRight - 88
        }

        // Also allow dragging from the gap/bleed around the bottom card.
        let bodyRect = NSRect(
            x: headerLeft,
            y: SpotlightClipLayout.bottomBleed,
            width: SpotlightClipLayout.contentWidth,
            height: max(0, headerBottom - SpotlightClipLayout.headerGap - SpotlightClipLayout.bottomBleed)
        )
        return !bodyRect.contains(point)
    }

    private func installView() {
        let view = SpotlightClipboardView(
            model: model,
            state: state,
            onCopy: { [weak self] item, closeAfter in
                self?.copy(item, closeAfter: closeAfter)
            },
            onPreferredHeightChange: { [weak self] height in
                self?.applyCanvasHeight(height)
            }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = NSAppearance(named: .darkAqua)
        hosting.sizingOptions = []
        panel.contentView = hosting
    }

    // MARK: - Global hotkey: ⌃⌘V

    private func hotKeyID(from event: EventRef) -> EventHotKeyID? {
        var fired = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &fired
        )
        return status == noErr ? fired : nil
    }

    private func registerHotKey() {
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData, let event else { return noErr }
                let controller = Unmanaged<SpotlightClipboardController>
                    .fromOpaque(userData).takeUnretainedValue()
                guard let firedID = controller.hotKeyID(from: event),
                      firedID.signature == spotlightHotKeySignature,
                      firedID.id == spotlightHotKeyID else {
                    return OSStatus(eventNotHandledErr)
                }
                DispatchQueue.main.async { [weak controller] in
                    controller?.toggle()
                }
                return noErr
            },
            1,
            &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            &hotKeyHandler
        )
        let hotKeyID = EventHotKeyID(signature: spotlightHotKeySignature, id: spotlightHotKeyID)
        let registerStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_V),
            UInt32(cmdKey | controlKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if handlerStatus != noErr || registerStatus != noErr {
            PersistentLogStore.shared.log(
                "clipboard panel · ctrl-cmd-v hotkey failed handler=\(handlerStatus) register=\(registerStatus)"
            )
        }
    }

    // MARK: - Show / hide

    func toggle() {
        if panel.isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        state.reset()
        let count = SpotlightClipFilter.items(from: model.clipFeed, query: state.query).count
        canvasHeight = SpotlightClipLayout.canvasHeight(itemCount: count)
        placePanel()
        panel.makeKeyAndOrderFront(nil)
        // Re-fire focus after the panel is key so typing works immediately.
        state.focusToken += 1
        // Nothing cached yet: ask the phone for its history once on open.
        if count == 0, model.bluetoothOK, !model.isClipOperating {
            model.refreshClipboard()
        }
    }

    func hide() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard menuTrackingCount == 0 else { return }
        if panel.isVisible {
            hide()
        }
    }

    func windowDidMove(_ notification: Notification) {
        guard resizeDepth == 0, panel.isVisible else { return }
        let defaults = UserDefaults.standard
        defaults.set(Double(panel.frame.minX), forKey: originXKey)
        defaults.set(Double(panel.frame.maxY), forKey: originTopYKey)
    }

    /// Uses the user's dragged top-left anchor when it still lands on a
    /// connected display; otherwise centers at ~13.5% from the top edge.
    private func panelFrame(for height: CGFloat) -> NSRect? {
        let width = SpotlightClipLayout.canvasWidth
        let defaults = UserDefaults.standard
        if defaults.object(forKey: originXKey) != nil,
           defaults.object(forKey: originTopYKey) != nil {
            let savedX = CGFloat(defaults.double(forKey: originXKey))
            let savedTopY = CGFloat(defaults.double(forKey: originTopYKey))
            let candidate = NSRect(x: savedX, y: savedTopY - height, width: width, height: height)
            let headerRect = NSRect(
                x: savedX + SpotlightClipLayout.horizontalBleed,
                y: savedTopY - SpotlightClipLayout.topBleed - SpotlightClipLayout.headerHeight,
                width: SpotlightClipLayout.contentWidth,
                height: SpotlightClipLayout.headerHeight
            )
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(headerRect) }) {
                return candidate
            }
        }
        let pointerScreen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        guard let screen = pointerScreen ?? NSScreen.main ?? NSScreen.screens.first else { return nil }
        let frame = screen.frame
        let topOffset = (frame.height * 0.135).rounded()
        let maxY = frame.maxY - topOffset + SpotlightClipLayout.topBleed
        let origin = NSPoint(
            x: (frame.midX - width / 2).rounded(),
            y: (maxY - height).rounded()
        )
        return NSRect(origin: origin, size: CGSize(width: width, height: height))
    }

    private func placePanel() {
        guard let frame = panelFrame(for: canvasHeight) else { return }
        resizeDepth += 1
        panel.setFrame(frame, display: true)
        resizeDepth -= 1
    }

    /// Resize with the top edge pinned so the Liquid Glass body grows or
    /// shrinks smoothly as filtering or a history load changes the row count.
    private func applyCanvasHeight(_ height: CGFloat) {
        guard height > 0, abs(height - canvasHeight) > 0.5 else { return }
        canvasHeight = height
        guard panel.isVisible, let frame = panelFrame(for: height) else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            resizeDepth += 1
            panel.setFrame(frame, display: true)
            resizeDepth -= 1
        } else {
            resizeDepth += 1
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.34
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().setFrame(frame, display: true)
            }, completionHandler: { [weak self] in
                guard let self else { return }
                self.resizeDepth = max(0, self.resizeDepth - 1)
            })
        }
    }

    // MARK: - Actions

    private func copy(_ item: ClipFeedItem, closeAfter: Bool) {
        switch item {
        case .text(let text, _), .link(let text, _):
            model.copyHistoryItem(text)
        case .image(let image):
            model.copyImageToPasteboard(image)
        }
        if closeAfter {
            hide()
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !flags.contains(.command),
              !flags.contains(.option),
              !flags.contains(.control) else { return false }

        let items = SpotlightClipFilter.items(from: model.clipFeed, query: state.query)
        switch event.keyCode {
        case 53: // Esc
            hide()
            return true
        case 36, 76: // Return / Enter
            guard !items.isEmpty else { return true }
            let index = min(max(0, state.selectedIndex), items.count - 1)
            copy(items[index], closeAfter: true)
            return true
        case 125: // Down
            guard !items.isEmpty else { return true }
            if state.isKeyboardSelected {
                state.selectedIndex = min(state.selectedIndex + 1, items.count - 1)
            }
            state.isKeyboardSelected = true
            return true
        case 126: // Up
            guard !items.isEmpty else { return true }
            if state.isKeyboardSelected {
                state.selectedIndex = max(state.selectedIndex - 1, 0)
            }
            state.isKeyboardSelected = true
            return true
        default:
            return false
        }
    }
}
