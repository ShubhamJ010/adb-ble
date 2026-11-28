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
}

/// One card in the unified clipboard feed: copied text, a shared link, or an
/// image that arrived from the phone.
struct ClipFeedItem: Identifiable {
    enum Kind: Equatable {
        case text
        case link
        case image
    }

    let id: String
    let kind: Kind
    let text: String
    let image: ClipFeedImage?
    let date: Date

    static func text(_ text: String, date: Date) -> ClipFeedItem {
        ClipFeedItem(
            id: "text:\(text)",
            kind: text.singleLinkURL == nil ? .text : .link,
            text: text,
            image: nil,
            date: date
        )
    }

    static func image(_ image: ClipFeedImage) -> ClipFeedItem {
        ClipFeedItem(
            id: "image:\(image.id)",
            kind: .image,
            text: "",
            image: image,
            date: image.date
        )
    }
}
