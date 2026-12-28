import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct LinkPreview {
    let url: URL
    let title: String?
    let description: String?
    let siteName: String?
    /// Up to 720px wide banner for the newest spotlight card.
    let image: NSImage?
    /// Pre-downscaled <= 96px thumbnail for compact 44x44 older cards.
    let thumbnail: NSImage?
    /// Pre-downscaled <= 64px favicon.
    let icon: NSImage?
    let fetchedAt: Date
}
