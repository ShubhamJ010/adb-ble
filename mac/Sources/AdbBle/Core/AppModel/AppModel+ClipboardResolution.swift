import AppKit
import Foundation

extension AppModel {
    func resolveClipText(_ displayText: String) -> String {
        clipboard.clipRecordLookupByFeedID["text:\(displayText)"]?.textBody ?? displayText
    }

    /// One chronological feed derived from store-backed records + image cache.
    var clipFeed: [ClipFeedItem] {
        let imagesBySHA = Dictionary(
            clipboard.clipFeedImages.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var items: [ClipFeedItem] = []
        items.reserveCapacity(visibleClipRecords.count)
        for record in visibleClipRecords {
            if record.isImage {
                guard let sha = record.sha256 ?? record.fileName, let image = imagesBySHA[sha] else { continue }
                items.append(.image(image))
            } else {
                let trimmed = record.trimmedText
                guard !trimmed.isEmpty else { continue }
                let display = record.isSensitive ? record.maskedText : trimmed
                items.append(.clip(display, date: record.date))
            }
        }
        items.sort { lhs, rhs in
            if lhs.date == rhs.date { return lhs.id < rhs.id }
            return lhs.date > rhs.date
        }
        return items
    }

    // MARK: - Pasteboard Helpers

    func copyHistoryItem(_ item: String) {
        let real = resolveClipText(item)
        copyToMacPasteboard(real)
        appendLog("copied item to clipboard")
    }

    func copyToMacPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ble.markLocalPasteboardChange()
    }
}
