import AppKit
import QuickLookUI
import SwiftUI

extension SpotlightClipboardController {
    func windowDidMove(_ notification: Notification) {
        guard resizeDepth == 0, panel.isVisible else { return }
        let defaults = UserDefaults.standard
        defaults.set(Double(panel.frame.minX), forKey: originXKey)
        defaults.set(Double(panel.frame.maxY), forKey: originTopYKey)
    }

    /// Uses the user's dragged top-left anchor when it still lands on a
    /// connected display; otherwise centers at ~13.5% from the top edge.
    func panelFrame(for height: CGFloat) -> NSRect? {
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

    func placePanel() {
        guard let frame = panelFrame(for: canvasHeight) else { return }
        resizeDepth += 1
        panel.setFrame(frame, display: true)
        resizeDepth -= 1
    }

    // MARK: - Actions

    /// Primary action (Return / row click): open links, save images, copy text.
    func performPrimaryAction(_ item: ClipFeedItem) {
        switch item {
        case .link(let text, _):
            if let url = text.singleLinkURL {
                NSWorkspace.shared.open(url)
            } else {
                model.clipboard.copyHistoryItem(text)
            }
        case .text(let text, _):
            if let url = text.singleLinkURL {
                NSWorkspace.shared.open(url)
            } else {
                model.clipboard.copyHistoryItem(text)
            }
        case .image(let image):
            model.clipboard.saveImageToDownloads(image)
        }
        hide()
    }

    func copy(_ item: ClipFeedItem, closeAfter: Bool) {
        switch item {
        case .text(let text, _), .link(let text, _):
            model.clipboard.copyHistoryItem(text)
        case .image(let image):
            model.clipboard.copyImageToPasteboard(image)
        }
        if closeAfter {
            hide()
        }
    }

    var anchorCardFrame: NSRect {
        let f = panel.frame
        let count = SpotlightClipFilter.items(from: model.clipboard.clipFeed, query: state.query).count
        let visibleHeight = SpotlightClipLayout.headerHeight
            + SpotlightClipLayout.headerGap
            + SpotlightClipLayout.bodyHeight(itemCount: count)
        let maxY = f.maxY - SpotlightClipLayout.topBleed
        return NSRect(
            x: f.minX + SpotlightClipLayout.horizontalBleed,
            y: maxY - visibleHeight,
            width: SpotlightClipLayout.contentWidth,
            height: visibleHeight
        )
    }

    func showQuickLook(for item: ClipFeedItem) {
        if case .image(let image) = item, !FileManager.default.fileExists(atPath: image.fileURL.path) {
            Task { @MainActor [weak self] in
                guard let self, let url = await self.model.clipboard.ensureImageFile(for: image) else { return }
                self.presentQuickLook(url: url)
            }
            return
        }
        guard let url = model.clipboard.quickLookURL(for: item) else { return }
        presentQuickLook(url: url)
    }

    func presentQuickLook(url: URL) {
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
                anchorWindow: anchorWindow,
                onKeyDown: { [weak self] event in
                    self?.handleKeyDown(event) ?? false
                }
            )
            self.lastPreviewFrame = QLPreviewPanel.shared()?.frame
        }
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !flags.contains(.command),
              !flags.contains(.option),
              !flags.contains(.control) else { return false }

        let items = SpotlightClipFilter.items(from: model.clipboard.clipFeed, query: state.query)
        switch event.keyCode {
        case 53: // Esc
            if QuickLookPreview.isVisible {
                MainActor.assumeIsolated { QuickLookPreview.close() }
                panel.makeKey()
                return true
            }
            hide()
            return true
        case 49: // Space — native macOS Quick Look (macOS HIG Rule 5.6)
            if QuickLookPreview.isVisible {
                MainActor.assumeIsolated { QuickLookPreview.close() }
                panel.makeKey()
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
