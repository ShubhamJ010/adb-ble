import AppKit
import Foundation

/// One image kept in the unified clipboard feed.
///
/// The phone streams the newest image; the Mac keeps the recent ones here so
/// the feed can show copied images and screenshots next to text and links.
struct ClipFeedImage: Identifiable {
    /// Wire SHA-256 from the phone. Unique per image and stable across refreshes.
    let id: String
    let fileURL: URL
    var thumbnail: NSImage?
    var dimensions: CGSize?
    let byteCount: Int
    let date: Date
    var displayName: String? = nil
    var mimeType: String? = nil
    var width: Int? = nil
    var height: Int? = nil
    var origin: Int = 0
    var recordID: Int64? = nil
    var sourceApp: String? = nil
    var isSensitive: Bool = false
    var isPinned: Bool = false
}

/// One card in the unified clipboard feed: copied text, a shared link, or an
/// image that arrived from the phone. The case is the card type, so no flag can
/// disagree with the payload.
enum ClipFeedItem: Identifiable {
    case text(String, date: Date)
    case link(String, date: Date)
    case image(ClipFeedImage)

    /// Text that is one URL becomes a link card.
    static func clip(_ text: String, date: Date) -> ClipFeedItem {
        text.singleLinkURL == nil ? .text(text, date: date) : .link(text, date: date)
    }

    var id: String {
        switch self {
        case .text(let text, _), .link(let text, _): return "text:\(text)"
        case .image(let image): return "image:\(image.id)"
        }
    }

    var date: Date {
        switch self {
        case .text(_, let date), .link(_, let date): return date
        case .image(let image): return image.date
        }
    }

    /// Clip text; nil for an image card.
    var text: String? {
        switch self {
        case .text(let text, _), .link(let text, _): return text
        case .image: return nil
        }
    }

    /// Image payload; nil for a text or link card.
    var imageCard: ClipFeedImage? {
        if case .image(let image) = self { return image }
        return nil
    }
}
