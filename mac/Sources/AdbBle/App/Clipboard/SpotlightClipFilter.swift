import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum SpotlightClipFilter {
    static func items(from feed: [ClipFeedItem], query: String) -> [ClipFeedItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return feed }
        return feed.filter { item in
            switch item {
            case .text(let text, _), .link(let text, _):
                return text.localizedCaseInsensitiveContains(trimmed)
            case .image(let image):
                if SpotlightClipRowModel.imageKind(image).localizedCaseInsensitiveContains(trimmed) {
                    return true
                }
                return SpotlightClipRowModel.imageTitle(image).localizedCaseInsensitiveContains(trimmed)
            }
        }
    }
}
