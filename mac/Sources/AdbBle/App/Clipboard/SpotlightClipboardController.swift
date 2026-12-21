import AppKit
import Carbon.HIToolbox
import QuartzCore
import QuickLookUI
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
    private var globalClickMonitor: Any?
    private var previewKeyMonitor: Any?
    private var dragStartScreen: NSPoint?
    private var dragStartOrigin: NSPoint?
    private var isDraggingPanel = false
    private var lastPreviewOpenAt = Date.distantPast
    private var lastPreviewFrame: NSRect?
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
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
        }
        if let previewKeyMonitor {
            NSEvent.removeMonitor(previewKeyMonitor)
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
        menuObservers.append(
            center.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self,
                      self.panel.isVisible,
                      Date().timeIntervalSince(self.lastPreviewOpenAt) < 1.0,
                      let ql = note.object as? NSWindow,
                      ql !== self.panel,
                      QuickLookPreview.isVisible,
                      ql === (MainActor.assumeIsolated { QLPreviewPanel.shared() }) else { return }
                ql.level = self.panel.level
                if let frame = self.lastPreviewFrame {
                    ql.setFrame(frame, display: true)
                }
                self.panel.makeKey()
                self.state.focusToken += 1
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
                guard let self else { return }
                if closeAfter {
                    self.performPrimaryAction(item)
                } else {
                    self.copy(item, closeAfter: false)
                }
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
        installGlobalClickMonitor()
        // Nothing cached yet: ask the phone for its history once on open.
        if count == 0, model.bluetoothOK, !model.isClipOperating {
            model.refreshClipboard()
        }
    }

    func hide() {
        removeGlobalClickMonitor()
        MainActor.assumeIsolated { QuickLookPreview.close() }
        guard panel.isVisible else { return }
        panel.orderOut(nil)
    }

    private func installGlobalClickMonitor() {
        if globalClickMonitor == nil {
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                guard let self, self.menuTrackingCount == 0 else { return }
                self.hide()
            }
        }
        if previewKeyMonitor == nil {
            previewKeyMonitor = NSEvent.addLocalMonitorForEvents(
                matching: .keyDown
            ) { [weak self] event in
                guard let self, self.panel.isVisible, QuickLookPreview.isVisible else { return event }
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                guard !flags.contains(.command),
                      !flags.contains(.option),
                      !flags.contains(.control) else { return event }
                switch event.keyCode {
                case 49, 53: // Space / Esc — always close Quick Look and refocus Spotlight
                    MainActor.assumeIsolated { QuickLookPreview.close() }
                    self.panel.makeKey()
                    return nil
                case 125, 126: // Down / Up — navigate even if Quick Look took focus
                    return self.handleKeyDown(event) ? nil : event
                default:
                    return event
                }
            }
        }
    }

    private func removeGlobalClickMonitor() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let previewKeyMonitor {
            NSEvent.removeMonitor(previewKeyMonitor)
            self.previewKeyMonitor = nil
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.menuTrackingCount == 0 else { return }
            // Quick Look runs an XPC view service that can momentarily shift key
            // focus; keep both open and let globalClickMonitor dismiss on click-out.
            if QuickLookPreview.isVisible || self.panel.isKeyWindow { return }
            if self.panel.isVisible {
                self.hide()
            }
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

    /// Primary action (Return / row click): open links, save images, copy text.
    private func performPrimaryAction(_ item: ClipFeedItem) {
        switch item {
        case .link(let text, _):
            if let url = text.singleLinkURL {
                NSWorkspace.shared.open(url)
            } else {
                model.copyHistoryItem(text)
            }
        case .text(let text, _):
            if let url = text.singleLinkURL {
                NSWorkspace.shared.open(url)
            } else {
                model.copyHistoryItem(text)
            }
        case .image(let image):
            model.saveImageToDownloads(image)
        }
        hide()
    }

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

    private var anchorCardFrame: NSRect {
        let f = panel.frame
        return NSRect(
            x: f.minX + SpotlightClipLayout.horizontalBleed,
            y: f.minY + SpotlightClipLayout.bottomBleed,
            width: SpotlightClipLayout.contentWidth,
            height: f.height - SpotlightClipLayout.topBleed - SpotlightClipLayout.bottomBleed
        )
    }

    private func previewFileName(_ raw: String, fallback: String) -> String {
        let cleaned = raw
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._- ")).inverted)
            .joined(separator: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let clipped = String(cleaned.prefix(40)).trimmingCharacters(in: .whitespaces)
        return clipped.isEmpty ? fallback : clipped
    }

    private func previewURL(for item: ClipFeedItem) -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("adbble-ql", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        switch item {
        case .image(let image):
            return image.fileURL
        case .text(let text, _), .link(let text, _):
            if let url = text.singleLinkURL {
                let host = previewFileName(url.host ?? "Link", fallback: "Link")
                let weblocURL = dir.appendingPathComponent("\(host).webloc")
                let plist: [String: String] = ["URL": url.absoluteString]
                guard let data = try? PropertyListSerialization.data(
                    fromPropertyList: plist,
                    format: .xml,
                    options: 0
                ) else { return nil }
                try? data.write(to: weblocURL, options: .atomic)
                return weblocURL
            }
            let name = previewFileName(text, fallback: "Clipboard Text")
            let txtURL = dir.appendingPathComponent("\(name).txt")
            guard (try? text.write(to: txtURL, atomically: true, encoding: .utf8)) != nil else {
                return nil
            }
            return txtURL
        }
    }

    private func showQuickLook(for item: ClipFeedItem) {
        guard let url = previewURL(for: item) else { return }
        let anchor = anchorCardFrame
        let level = panel.level
        let anchorWindow = panel
        lastPreviewOpenAt = Date()
        MainActor.assumeIsolated {
            QuickLookPreview.present(
                url,
                beside: anchor,
                level: level,
                keepAnchorKey: true,
                anchorWindow: anchorWindow
            )
            self.lastPreviewFrame = QLPreviewPanel.shared()?.frame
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
            if QuickLookPreview.isVisible {
                MainActor.assumeIsolated { QuickLookPreview.close() }
                return true
            }
            hide()
            return true
        case 49: // Space — native macOS Quick Look (macOS HIG Rule 5.6)
            if QuickLookPreview.isVisible {
                MainActor.assumeIsolated { QuickLookPreview.close() }
                return true
            }
            guard !items.isEmpty, state.isKeyboardSelected || state.query.isEmpty else {
                return false
            }
            let index = min(max(0, state.selectedIndex), items.count - 1)
            state.selectedIndex = index
            state.isKeyboardSelected = true
            showQuickLook(for: items[index])
            return true
        case 36, 76: // Return = primary (open link / save image / copy text); Shift+Return = always copy
            guard !items.isEmpty else { return true }
            let index = min(max(0, state.selectedIndex), items.count - 1)
            if flags.contains(.shift) {
                copy(items[index], closeAfter: true)
            } else {
                performPrimaryAction(items[index])
            }
            return true
        case 125: // Down
            guard !items.isEmpty else { return true }
            if state.isKeyboardSelected {
                state.selectedIndex = min(state.selectedIndex + 1, items.count - 1)
            }
            state.isKeyboardSelected = true
            if QuickLookPreview.isVisible {
                showQuickLook(for: items[state.selectedIndex])
            }
            return true
        case 126: // Up
            guard !items.isEmpty else { return true }
            if state.isKeyboardSelected {
                state.selectedIndex = max(state.selectedIndex - 1, 0)
            }
            state.isKeyboardSelected = true
            if QuickLookPreview.isVisible {
                showQuickLook(for: items[state.selectedIndex])
            }
            return true
        default:
            return false
        }
    }
}
