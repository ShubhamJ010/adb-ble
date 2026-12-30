import AppKit
import QuickLookUI
import SwiftUI

extension SpotlightClipboardController {
    var isVisible: Bool { panel.isVisible }

    func observeMenuTracking() {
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

    func configurePanel() {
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
    func installDragMonitor() {
        dragMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            switch event.type {
            case .leftMouseDown:
                guard event.window === self.panel else {
                    self.dragStartScreen = nil
                    self.dragStartOrigin = nil
                    self.isDraggingPanel = false
                    return event
                }
                let point = event.locationInWindow
                if self.isInsideVisibleCards(point) {
                    if self.canStartDrag(at: point) {
                        self.dragStartScreen = NSEvent.mouseLocation
                        self.dragStartOrigin = self.panel.frame.origin
                        self.isDraggingPanel = false
                    } else {
                        self.dragStartScreen = nil
                        self.dragStartOrigin = nil
                        self.isDraggingPanel = false
                    }
                    return event
                }
                // Click landed in the transparent region below/beside a short card.
                if self.menuTrackingCount == 0 {
                    self.hide()
                }
                return nil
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

    func isInsideVisibleCards(_ point: NSPoint) -> Bool {
        let count = SpotlightClipFilter.items(from: model.clipboard.clipFeed, query: state.query).count
        let visibleBodyHeight = SpotlightClipLayout.bodyHeight(itemCount: count)
        let left = SpotlightClipLayout.horizontalBleed
        let right = left + SpotlightClipLayout.contentWidth
        let headerTop = panel.frame.height - SpotlightClipLayout.topBleed
        let headerBottom = headerTop - SpotlightClipLayout.headerHeight
        let bodyTop = headerBottom - SpotlightClipLayout.headerGap
        let bodyBottom = bodyTop - visibleBodyHeight

        let headerRect = NSRect(x: left, y: headerBottom, width: right - left, height: SpotlightClipLayout.headerHeight)
        let bodyRect = NSRect(x: left, y: bodyBottom, width: right - left, height: visibleBodyHeight)
        return headerRect.contains(point) || bodyRect.contains(point)
    }

    func canStartDrag(at point: NSPoint) -> Bool {
        let headerTop = panel.frame.height - SpotlightClipLayout.topBleed
        let headerBottom = headerTop - SpotlightClipLayout.headerHeight
        let headerLeft = SpotlightClipLayout.horizontalBleed
        let headerRight = headerLeft + SpotlightClipLayout.contentWidth

        if point.y >= headerBottom, point.y <= headerTop,
           point.x >= headerLeft, point.x <= headerRight {
            // Keep trailing clear button and ellipsis menu clickable.
            return point.x <= headerRight - 88
        }
        return false
    }

    func installView() {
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
            onPreferredHeightChange: { _ in }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = NSAppearance(named: .darkAqua)
        hosting.sizingOptions = []
        panel.contentView = hosting
    }

    // MARK: - Show / hide

    func show() {
        presentationID += 1
        let currentID = presentationID
        let wasVisible = panel.isVisible
        isHiding = false
        state.reset()
        let count = SpotlightClipFilter.items(from: model.clipboard.clipFeed, query: state.query).count
        placePanel()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = 1
        if reduceMotion {
            state.isHeaderPresented = true
            state.isBodyPresented = true
            panel.makeKeyAndOrderFront(nil)
            state.focusToken += 1
        } else if wasVisible {
            panel.makeKeyAndOrderFront(nil)
            state.focusToken += 1
            withAnimation(.smooth(duration: SpotlightClipLayout.headerOpenDuration)) {
                state.isHeaderPresented = true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + SpotlightClipLayout.bodyOpenDelay) { [weak self] in
                guard let self, self.presentationID == currentID, self.panel.isVisible else { return }
                withAnimation(.smooth(duration: SpotlightClipLayout.bodyOpenDuration)) {
                    self.state.isBodyPresented = true
                }
            }
        } else {
            // Order in with both surfaces absent, then conditionally insert
            // header and body inside GlassEffectContainer so native
            // `.glassEffectTransition(.materialize)` runs cleanly with zero
            // opacity/scale fighting the backdrop layer.
            state.isHeaderPresented = false
            state.isBodyPresented = false
            panel.makeKeyAndOrderFront(nil)
            state.focusToken += 1
            DispatchQueue.main.async { [weak self] in
                guard let self, self.presentationID == currentID, self.panel.isVisible else { return }
                withAnimation(.smooth(duration: SpotlightClipLayout.headerOpenDuration)) {
                    self.state.isHeaderPresented = true
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + SpotlightClipLayout.bodyOpenDelay) { [weak self] in
                guard let self, self.presentationID == currentID, self.panel.isVisible else { return }
                withAnimation(.smooth(duration: SpotlightClipLayout.bodyOpenDuration)) {
                    self.state.isBodyPresented = true
                }
            }
        }

        installGlobalClickMonitor()
        // Nothing cached yet: ask the phone for its history once on open.
        if count == 0, model.link.bluetoothOK, !model.clipboard.isClipOperating {
            model.clipboard.refreshClipboard()
        }
    }

    func hide() {
        removeGlobalClickMonitor()
        MainActor.assumeIsolated { QuickLookPreview.close() }
        // Ignore duplicate hide calls (e.g. global click monitor + resignKey).
        guard panel.isVisible, !isHiding else { return }
        isHiding = true
        presentationID += 1
        let currentID = presentationID

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            isHiding = false
            state.isHeaderPresented = false
            state.isBodyPresented = false
            panel.orderOut(nil)
            return
        }

        // Exact mirror of open: body dematerializes first, then header 50ms later.
        withAnimation(.smooth(duration: SpotlightClipLayout.bodyCloseDuration)) {
            state.isBodyPresented = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + SpotlightClipLayout.headerCloseDelay) { [weak self] in
            guard let self, self.presentationID == currentID else { return }
            withAnimation(.smooth(duration: SpotlightClipLayout.headerCloseDuration)) {
                self.state.isHeaderPresented = false
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + SpotlightClipLayout.totalCloseDuration) { [weak self] in
            guard let self, self.presentationID == currentID else { return }
            self.isHiding = false
            self.panel.orderOut(nil)
        }
    }

    func installGlobalClickMonitor() {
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

    func removeGlobalClickMonitor() {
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

}
