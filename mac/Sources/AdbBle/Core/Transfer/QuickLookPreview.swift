import AppKit
import QuickLookUI

/// One-file Quick Look panel for a document the phone just shared.
///
/// `QLPreviewPanel` holds only a weak data source, so the singleton keeps
/// itself alive and holds the item it is showing.
final class QuickLookPreview: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPreview()

    private var item: URL?

    /// Shows `url` in Quick Look. The file stays where it was saved.
    @MainActor
    static func present(_ url: URL) {
        guard let panel = QLPreviewPanel.shared() else { return }
        let previewer = shared
        previewer.item = url
        panel.dataSource = previewer
        panel.delegate = previewer
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        item == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        item as NSURL?
    }
}
