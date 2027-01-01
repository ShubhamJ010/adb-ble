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
        let minX = max(layout.frame.minX, visibleFrame.minX)
        let maxX = min(layout.frame.maxX, visibleFrame.maxX)
        return NSRect(
            x: minX,
            y: layout.frame.minY,
            width: max(1, maxX - minX),
            height: layout.frame.height
        )
    }

    /// Settled pocket panel frame: the screen-edge wedge slice plus an inward
    /// margin (`pocketEdgeTabReach`) that holds the edge-attached Apps tab.
    /// The mirror itself stays glued to the screen edge.
    static func pocketPanelFrame(
        layout: PocketLayout,
        side: SnapSide,
        visibleFrame: NSRect,
        reach: CGFloat = pocketEdgeTabReach
    ) -> NSRect {
        let clipped = pocketClippedFrame(layout: layout, visibleFrame: visibleFrame)
        let margin = min(reach, max(0, visibleFrame.width - clipped.width))
        switch side {
        case .right:
            return NSRect(
                x: clipped.minX - margin,
                y: clipped.minY,
                width: clipped.width + margin,
                height: clipped.height
            )
        case .left:
            return NSRect(
                x: clipped.minX,
                y: clipped.minY,
                width: clipped.width + margin,
                height: clipped.height
            )
        }
    }

    /// Center of the edge tab inside the pocket panel's top-left-origin
    /// coordinates, seated diagonally on the wedge's rounded top corner.
    static func pocketEdgeTabCenterLocal(
        phoneSize: NSSize,
        side: SnapSide,
        panelWidth: CGFloat = pocketPeekWidth + pocketEdgeTabReach,
        peek: CGFloat = pocketPeekWidth
    ) -> CGPoint {
        let radians = pocketAngleDegrees * .pi / 180
        let cornerX = side == .right ? panelWidth - peek : peek
        let cornerY = phoneSize.width * sin(radians)
        let outwardX: CGFloat = side == .right ? -0.866_025_403_8 : 0.866_025_403_8
        let outwardY: CGFloat = -0.5
        let outset = pocketEdgeTabCornerOutset
        return CGPoint(
            x: cornerX + outwardX * outset,
            y: cornerY + outwardY * outset
        )
    }

    /// Screen rect of the revealed edge-attached Apps tab, optionally expanded
    /// by its invisible hit padding.
    static func pocketEdgeTabRect(
        phoneSize: NSSize,
        side: SnapSide,
        visibleFrame: NSRect,
        includeHitPadding: Bool = true,
        peek: CGFloat = pocketPeekWidth
    ) -> NSRect {
        let layout = pocketLayout(phoneSize: phoneSize, side: side, visibleFrame: visibleFrame, peek: peek)
        let panelFrame = pocketPanelFrame(
            layout: layout, side: side, visibleFrame: visibleFrame, reach: pocketEdgeTabReach)
        let centerLocal = pocketEdgeTabCenterLocal(
            phoneSize: phoneSize, side: side, panelWidth: panelFrame.width, peek: peek)
        let tabWidth = pocketEdgeTabSize
        let tabHeight = pocketEdgeTabSize
        let centerX = panelFrame.minX + centerLocal.x
        let centerY = panelFrame.maxY - centerLocal.y
        let pad = includeHitPadding ? pocketEdgeTabHitPadding : 0
        return NSRect(
            x: centerX - tabWidth / 2 - pad,
            y: centerY - tabHeight / 2 - pad,
            width: tabWidth + 2 * pad,
            height: tabHeight + 2 * pad
        )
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

    func isCursorOverPocketControl(_ screenPoint: NSPoint) -> Bool {
        guard isPocketed, !isPocketEdgeHidden, pocketAppsVisible,
              let screen = panel.screen ?? activeScreen() else {
            return false
        }
        let phoneSize = pocketPhoneSize ?? panel.frame.size
        let rect = Self.pocketEdgeTabRect(
            phoneSize: phoneSize,
            side: pocketSide,
            visibleFrame: screen.visibleFrame
        )
        return rect.contains(screenPoint)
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
        let panelFrame = Self.pocketPanelFrame(layout: layout, side: pocketSide, visibleFrame: visible)
        let hiddenOriginX: CGFloat = pocketSide == .right
            ? visible.maxX
            : visible.minX - panelFrame.width
        let hiddenFrame = NSRect(
            x: hiddenOriginX,
            y: panelFrame.minY,
            width: panelFrame.width,
            height: panelFrame.height
        )
        isPocketEdgeHidden = hidden
        pocketAnimationGeneration &+= 1
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if hidden {
            cancelPocketAutoHideWork()
            pocketAppsVisible = false
            panelState.isPocketAppsRevealed = false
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
                    panel.animator().setFrame(panelFrame, display: true)
                    panel.animator().alphaValue = 1
                }
            } else {
                panel.setFrame(panelFrame, display: true, animate: false)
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
        let overControl = isCursorOverPocketControl(mouse)
        isHovering = overEdge
        if overEdge || overControl {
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

    func revealPocketAppsButton() {
        guard isPocketed, !isPocketEdgeHidden, !pocketAppsVisible else { return }
        pocketAppsVisible = true
        panelState.isPocketAppsRevealed = true
    }

    func schedulePocketAppsHideIfNeeded() {
        guard isPocketed, pocketAppsVisible,
              !isHovering, !isHoveringPocketApps, !isPocketAppsPopoverOpen else { return }
        pocketAppsVisible = false
        panelState.isPocketAppsRevealed = false
    }

    func hidePocketAppsButton() {
        removePocketMouseMonitor()
        pocketAppsVisible = false
        panelState.isPocketAppsRevealed = false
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
