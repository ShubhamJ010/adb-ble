import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct SpotlightClipRowModel {
    static let plainTextIcon: NSImage = NSWorkspace.shared.icon(for: .plainText)

    let item: ClipFeedItem
    let title: String
    let subtitle: String
    let symbolName: String
    let thumbnail: NSImage?
    let favicon: NSImage?
    let linkURL: URL?

    init(item: ClipFeedItem, preview: LinkPreview? = nil) {
        self.item = item
        switch item {
        case .text(let text, let date), .link(let text, let date):
            let url = text.singleLinkURL
            self.linkURL = url
            if url != nil {
                let previewTitle = preview?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                self.title = (previewTitle?.isEmpty == false) ? previewTitle! : Self.flatTitle(text)
                self.subtitle = "Link · \(Self.copied(date))"
                self.symbolName = "link"
                self.thumbnail = preview?.thumbnail ?? preview?.image
                self.favicon = preview?.icon
            } else {
                self.title = Self.flatTitle(text)
                self.subtitle = "Text · \(Self.copied(date))"
                self.symbolName = "doc.text.fill"
                self.thumbnail = nil
                self.favicon = nil
            }
        case .image(let image):
            self.title = Self.imageTitle(image)
            self.subtitle = "\(Self.imageKind(image)) · \(Self.copied(image.date))"
            self.symbolName = "photo"
            self.thumbnail = image.thumbnail
            self.favicon = nil
            self.linkURL = nil
        }
    }

    static func flatTitle(_ text: String) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.isEmpty ? "(whitespace)" : collapsed
    }

    static func imageTitle(_ image: ClipFeedImage) -> String {
        if let display = image.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !display.isEmpty {
            if display.lowercased().hasPrefix("screenshot_") { return "Screenshot" }
            let stem = (display as NSString).deletingPathExtension
            if !ClipImagePath.isValidSHA(stem), !display.hasPrefix("synced_clip_") {
                return display
            }
        }
        let name = image.fileURL.lastPathComponent
        let stem = image.fileURL.deletingPathExtension().lastPathComponent
        if !name.isEmpty, !name.hasPrefix("synced_clip_"), !ClipImagePath.isValidSHA(stem) {
            return name
        }
        return dateTitle(image.date)
    }

    static func imageKind(_ image: ClipFeedImage) -> String {
        switch image.fileURL.pathExtension.lowercased() {
        case "png": return "PNG image"
        case "jpg", "jpeg": return "JPEG image"
        case "webp": return "WebP image"
        default: return "Image"
        }
    }

    static func time(_ date: Date) -> String {
        timeFormatter.string(from: date)
    }

    /// "Copied 12:18 AM" today, "Copied yesterday" the day before, then a date.
    static func copied(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return "Copied \(time(date))"
        }
        if Calendar.current.isDateInYesterday(date) {
            return "Copied yesterday"
        }
        return "Copied \(dayFormatter.string(from: date))"
    }

    static func dateTitle(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return "Today, \(time(date))"
        }
        if Calendar.current.isDateInYesterday(date) {
            return "Yesterday, \(time(date))"
        }
        return "\(dayFormatter.string(from: date)), \(time(date))"
    }

    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        return formatter
    }()

    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter
    }()
}
