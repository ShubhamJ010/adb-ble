import AppKit

extension MenuBarPanelController {
    func preferredHostingSize() -> NSSize {
        let preferred = hosting.preferredContentSize
        let fitting = hosting.view.fittingSize
        let width = preferred.width > 0 ? preferred.width : (fitting.width > 0 ? fitting.width : 334)
        let height = preferred.height > 0 ? preferred.height : (fitting.height > 0 ? fitting.height : 460)
        return NSSize(width: width, height: ceil(height) + Self.arrowHeight)
    }

    func computePanelFrame(for size: NSSize, relativeTo button: NSStatusBarButton) -> NSRect {
        let btnRect = buttonScreenFrame(button)
        let screen = button.window?.screen
            ?? NSScreen.screens.first { $0.frame.intersects(btnRect) }
            ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let totalHeight = size.height + Self.bottomBleed

        let x = min(
            max((btnRect.midX - size.width / 2).rounded(), visible.minX + Self.screenMargin),
            visible.maxX - size.width - Self.screenMargin
        )
        let top = min(btnRect.minY - Self.panelGap, visible.maxY - Self.panelGap).rounded()
        let y = max(top - totalHeight, visible.minY + Self.screenMargin - Self.bottomBleed)
        return NSRect(x: x, y: y, width: size.width, height: totalHeight)
    }

    func buttonScreenFrame(_ button: NSStatusBarButton) -> NSRect {
        guard let win = button.window else { return .zero }
        let inWindow = button.convert(button.bounds, to: nil)
        return win.convertToScreen(inWindow)
    }

    func statusTitleScreenRect(for button: NSStatusBarButton, fallback: NSRect) -> NSRect {
        guard let win = button.window, let cell = button.cell else { return fallback }
        let titleRect = cell.titleRect(forBounds: button.bounds)
        guard !titleRect.isEmpty else { return fallback }
        let rendered = button.attributedTitle.size()
        let width = (rendered.width > 1 && rendered.width < titleRect.width) ? rendered.width : titleRect.width
        let height = (rendered.height > 1 && rendered.height < titleRect.height) ? rendered.height : titleRect.height
        let baselineOffset: CGFloat = button.attributedTitle.length > 0
            ? (button.attributedTitle.attribute(.baselineOffset, at: 0, effectiveRange: nil) as? CGFloat ?? 0)
            : 0
        let clampedRect = NSRect(
            x: titleRect.minX,
            y: titleRect.minY + (titleRect.height - height) / 2 - baselineOffset,
            width: width,
            height: height
        )
        let inWindow = button.convert(clampedRect, to: nil)
        return win.convertToScreen(inWindow)
    }

    /// Converts the SwiftUI `targetRectInRoot` (flipped top-left origin inside the panel,
    /// offset below the top popover arrow) into AppKit screen coordinates (bottom-left origin).
    func targetScreenRect(in panelFrame: NSRect) -> CGRect {
        let r = flightState.targetRectInRoot
        guard r.width > 1, r.height > 1 else { return .zero }
        let screenX = panelFrame.minX + r.minX
        let screenY = panelFrame.maxY - Self.arrowHeight - r.maxY
        return CGRect(x: screenX, y: screenY, width: r.width, height: r.height)
    }

    func syncClipSize(_ size: NSSize) {
        guard size.height > 0 else { return }
        let targetFrame = NSRect(origin: .zero, size: size)
        let rootFrame = NSRect(x: 0, y: 0, width: size.width, height: size.height + Self.bottomBleed)
        if rootContainer.frame != rootFrame {
            rootContainer.frame = rootFrame
        }
        if abs(clipView.frame.width - size.width) > 0.5 || abs(clipView.frame.height - size.height) > 0.5 {
            clipView.frame = targetFrame
        }
        if materialView.frame != targetFrame {
            materialView.frame = targetFrame
        }
        rootContainer.needsLayout = true
    }

    func layoutHostingView() {
        let width = clipView.bounds.width > 0 ? clipView.bounds.width : 334
        let fitting = hosting.preferredContentSize.height > 0
            ? hosting.preferredContentSize.height
            : hosting.view.fittingSize.height
        let height = contentHeight > 0 ? contentHeight : max(fitting, clipView.bounds.height - Self.arrowHeight)
        let frame = NSRect(x: 0, y: Self.arrowHeight, width: width, height: height)
        guard hosting.view.frame != frame else { return }
        hosting.view.frame = frame
    }
}
