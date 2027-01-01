import AppKit
import SwiftUI

extension MirrorPanelController {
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
        let overhang = pocketTabOverhang
        let minX = max(layout.frame.minX - overhang, visibleFrame.minX)
        let maxX = min(layout.frame.maxX + overhang, visibleFrame.maxX)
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

    /// Y of the peeking top corner of the tilted phone in pocket-window
    /// coordinates (top-left origin).
    static func pocketCornerFromTop(phoneSize: NSSize) -> CGFloat {
        let radians = pocketAngleDegrees * .pi / 180
        let rotH = phoneSize.width * sin(radians) + phoneSize.height * cos(radians)
        return rotH / 2
            + (phoneSize.width / 2) * sin(radians)
            - (phoneSize.height / 2) * cos(radians)
    }

    /// Center of the revealed pocket Apps tab in pocket-window coordinates
    /// (top-left origin): aligned diagonally with the tilted corner app icon
    /// so the tab emerges cleanly along the corner normal.
    static func pocketTabCenter(
        phoneSize: NSSize,
        side: SnapSide,
        panelSize: CGFloat = pocketAppsPanelSize
    ) -> CGPoint {
        let cornerFromTop = pocketCornerFromTop(phoneSize: phoneSize)
        let x: CGFloat
        switch side {
        case .right:
            x = pocketTabOverhang - 4
        case .left:
            x = pocketPeekWidth + 4
        }
        return CGPoint(x: x, y: cornerFromTop - 3)
    }

    /// Resting spot for the hidden tab: a tiny droplet tucked diagonally
    /// inside the mirror's rounded top corner so revealing grows outward
    /// along the corner normal (up-left on right edge, up-right on left edge).
    static func pocketHiddenTabCenter(
        phoneSize: NSSize,
        side: SnapSide,
        panelSize: CGFloat = pocketAppsPanelSize
    ) -> CGPoint {
        let center = pocketTabCenter(phoneSize: phoneSize, side: side, panelSize: panelSize)
        let tuckX: CGFloat = 18
        let tuckY: CGFloat = 15
        let x = side == .right ? center.x + tuckX : center.x - tuckX
        return CGPoint(x: x, y: center.y + tuckY)
    }

    /// True when a screen point lands inside the visible tilted phone wedge
    /// (not the empty transparent area of the rotated bounding box).
    static func isPointInPocketWedge(
        _ point: NSPoint,
        phoneSize: NSSize,
        side: SnapSide,
        visibleFrame: NSRect,
        peek: CGFloat = pocketPeekWidth
    ) -> Bool {
        let layout = pocketLayout(
            phoneSize: phoneSize, side: side, visibleFrame: visibleFrame, peek: peek)
        let clipped = pocketClippedFrame(layout: layout, visibleFrame: visibleFrame)
        guard clipped.contains(point) else { return false }
        let dx = point.x - layout.frame.midX
        let dy = point.y - layout.frame.midY
        let radians = -layout.rotation * .pi / 180
        let localX = dx * cos(radians) - dy * sin(radians)
        let localY = dx * sin(radians) + dy * cos(radians)
        let rect = CGRect(
            x: -phoneSize.width / 2,
            y: -phoneSize.height / 2,
            width: phoneSize.width,
            height: phoneSize.height)
        let radius = min(22, min(phoneSize.width, phoneSize.height) / 2)
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            .contains(CGPoint(x: localX, y: localY))
    }

    func isCursorOverPocketWedge(_ screenPoint: NSPoint) -> Bool {
        guard isPocketed, !isPocketEdgeHidden, let screen = panel.screen ?? activeScreen() else {
            return false
        }
        let phoneSize = pocketPhoneSize ?? panel.frame.size
        return Self.isPointInPocketWedge(
            screenPoint, phoneSize: phoneSize, side: pocketSide, visibleFrame: screen.visibleFrame)
    }

    func isCursorOverPocketTab(_ screenPoint: NSPoint) -> Bool {
        guard isPocketed, !isPocketEdgeHidden, pocketAppsVisible,
              let screen = panel.screen ?? activeScreen() else { return false }
        let phoneSize = pocketPhoneSize ?? panel.frame.size
        let visible = screen.visibleFrame
        let layout = Self.pocketLayout(phoneSize: phoneSize, side: pocketSide, visibleFrame: visible)
        let frame = Self.pocketClippedFrame(layout: layout, visibleFrame: visible)
        let center = Self.pocketTabCenter(phoneSize: phoneSize, side: pocketSide)
        let screenCenter = NSPoint(x: frame.minX + center.x, y: frame.maxY - center.y)
        return hypot(screenPoint.x - screenCenter.x, screenPoint.y - screenCenter.y)
            <= Self.pocketAppsPanelSize / 2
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

    func setPocketEdgeHidden(_ hidden: Bool, animated: Bool) {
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

    func installPocketMouseMonitor() {
        guard pocketMouseMonitor == nil else { return }
        pocketMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updatePocketHoverFromCursor()
            }
        }
    }

    func removePocketMouseMonitor() {
        if let pocketMouseMonitor {
            NSEvent.removeMonitor(pocketMouseMonitor)
            self.pocketMouseMonitor = nil
        }
    }

    func updatePocketHoverFromCursor() {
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
        let overEdge = isCursorOverPocketWedge(mouse)
        let overButton = isCursorOverPocketTab(mouse)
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

    func handlePocketTabHover(_ hovering: Bool) {
        if hovering {
            guard isPocketed, pocketAppsVisible else { return }
            isHoveringPocketApps = true
            cancelPocketAutoHideWork()
        } else {
            let mouse = NSEvent.mouseLocation
            if isCursorOverPocketWedge(mouse) || isCursorOverPocketTab(mouse) {
                return
            }
            isHoveringPocketApps = false
            schedulePocketAppsHideIfNeeded()
            schedulePocketAutoHideIfNeeded()
        }
    }

    func handlePocketTabPopover(_ open: Bool) {
        isPocketAppsPopoverOpen = open
        if open {
            cancelPocketAutoHideWork()
        } else {
            schedulePocketAppsHideIfNeeded()
            schedulePocketAutoHideIfNeeded()
        }
    }

    func revealPocketAppsButton() {
        guard isPocketed, !pocketAppsVisible else { return }
        pocketAppsVisible = true
    }

    func schedulePocketAppsHideIfNeeded() {
        guard isPocketed, pocketAppsVisible,
              !isHovering, !isHoveringPocketApps, !isPocketAppsPopoverOpen else { return }
        pocketAppsVisible = false
    }

    func hidePocketAppsButton() {
        removePocketMouseMonitor()
        pocketAppsVisible = false
        isHoveringPocketApps = false
        isPocketAppsPopoverOpen = false
    }

    func openAppFromPocket(_ package: String) {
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
}
