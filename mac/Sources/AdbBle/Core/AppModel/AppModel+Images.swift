import AppKit
import CryptoKit
import Foundation

/// Image type as one closed set. Detection, file extension, MIME and pasteboard
/// type all read from here, so adding a format never means chasing three switches.
enum ImageFormat {
    case png
    case jpeg
    case webp

    init(mimeType: String) {
        if mimeType.contains("jpeg") {
            self = .jpeg
        } else if mimeType.contains("webp") {
            self = .webp
        } else {
            self = .png
        }
    }

    static func detect(_ data: Data) -> ImageFormat {
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
        if data.count >= 12,
           data.prefix(4).elementsEqual("RIFF".utf8),
           data.dropFirst(8).prefix(4).elementsEqual("WEBP".utf8) {
            return .webp
        }
        return .png
    }

    var mimeType: String {
        switch self {
        case .png: "image/png"
        case .jpeg: "image/jpeg"
        case .webp: "image/webp"
        }
    }

    var fileExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        case .webp: "webp"
        }
    }

    var pasteboardType: NSPasteboard.PasteboardType {
        switch self {
        case .png: .png
        case .jpeg: NSPasteboard.PasteboardType("public.jpeg")
        case .webp: NSPasteboard.PasteboardType("org.webmproject.webp")
        }
    }
}
