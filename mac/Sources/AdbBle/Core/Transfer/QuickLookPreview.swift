import AppKit
import QuickLookUI

/// One-file Quick Look panel for a document the phone just shared.
///
/// `QLPreviewPanel` holds only a weak data source, so the singleton keeps
/// itself alive and holds the item it is showing.
final class QuickLookPreview: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPreview()

    private var item: URL?
    private var onKeyDown: ((NSEvent) -> Bool)?

    static var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && (QLPreviewPanel.shared()?.isVisible ?? false)
    }

    static var currentURL: URL? {
        isVisible ? shared.item : nil
    }

    static var isKeyWindow: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && (QLPreviewPanel.shared()?.isKeyWindow ?? false)
    }

    @MainActor
    static func close() {
        shared.item = nil
        shared.onKeyDown = nil
        guard isVisible else { return }
        QLPreviewPanel.shared()?.close()
    }

    /// Shows `url` in Quick Look. When `beside` is given, places the panel
    /// next to that card frame (preferring right, falling back to left) at
    /// `level` without stealing key focus when `keepAnchorKey` is true.
    @MainActor
    static func present(
        _ url: URL,
        beside anchorRect: NSRect? = nil,
        level: NSWindow.Level? = nil,
        keepAnchorKey: Bool = false,
        anchorWindow: NSWindow? = nil,
        onKeyDown: ((NSEvent) -> Bool)? = nil
    ) {
        guard let panel = QLPreviewPanel.shared() else { return }
        let previewer = shared
        previewer.item = url
        previewer.onKeyDown = onKeyDown
        panel.dataSource = previewer
        panel.delegate = previewer
        if let level {
            panel.level = level
        }
        panel.reloadData()
        let targetFrame: NSRect? = anchorRect.map {
            let size = NSSize(width: 480, height: min(460, max(320, $0.height)))
            return frame(ofSize: size, beside: $0)
        }
        if let targetFrame {
            panel.setFrame(targetFrame, display: true)
        }
        if keepAnchorKey {
            panel.orderFront(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
        // First cold presentation lets QLPreviewPanel reset its frame/level to
        // center defaults; re-apply once ordered front, then hand key focus back.
        if let level {
            panel.level = level
        }
        if let targetFrame {
            panel.setFrame(targetFrame, display: true)
            DispatchQueue.main.async {
                if let level { panel.level = level }
                if panel.isVisible {
                    panel.setFrame(targetFrame, display: true)
                }
                if keepAnchorKey, let anchorWindow, anchorWindow.isVisible {
                    anchorWindow.makeKey()
                }
            }
        } else if keepAnchorKey, let anchorWindow, anchorWindow.isVisible {
            anchorWindow.makeKey()
        }
    }

    private static func frame(ofSize size: NSSize, beside anchor: NSRect) -> NSRect {
        let gap: CGFloat = 14
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? anchor
        // Prefer the right edge; flip to the left if there isn't enough room.
        var x = anchor.maxX + gap
        if x + size.width > visible.maxX - 8 {
            x = anchor.minX - gap - size.width
        }
        x = max(visible.minX + 8, min(x, visible.maxX - size.width - 8))
        let y = max(visible.minY + 8, min(anchor.maxY - size.height, visible.maxY - size.height - 8))
        return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        item == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        item as NSURL?
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        return onKeyDown?(event) ?? false
    }
}
