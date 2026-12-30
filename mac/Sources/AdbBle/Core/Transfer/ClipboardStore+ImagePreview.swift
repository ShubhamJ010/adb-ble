import AppKit
import CryptoKit
import Foundation

extension ClipboardStore {
    func openImageInPreview(_ image: ClipFeedImage) {
        if FileManager.default.fileExists(atPath: image.fileURL.path) {
            openImage(at: image.fileURL)
            return
        }
        Task { @MainActor [weak self] in
            guard let self, let url = await self.ensureImageFile(for: image) else { return }
            self.openImage(at: url)
        }
    }

    func openImage(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Builds a Quick Look previewable URL for any clip item (image file,
    /// `.webloc` for links, or `.txt` for plain text).
    func quickLookURL(for item: ClipFeedItem) -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("adbble-ql", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        switch item {
        case .image(let image):
            return image.fileURL
        case .text(let text, _), .link(let text, _):
            let resolved = resolveClipText(text)
            if let url = resolved.singleLinkURL {
                let host = Self.quickLookFileName(url.host ?? "Link", fallback: "Link")
                let weblocURL = dir.appendingPathComponent("\(host).webloc")
                let plist: [String: String] = ["URL": url.absoluteString]
                guard let data = try? PropertyListSerialization.data(
                    fromPropertyList: plist,
                    format: .xml,
                    options: 0
                ) else { return nil }
                try? data.write(to: weblocURL, options: .atomic)
                return weblocURL
            }
            let name = Self.quickLookFileName(resolved, fallback: "Clipboard Text")
            let txtURL = dir.appendingPathComponent("\(name).txt")
            guard (try? resolved.write(to: txtURL, atomically: true, encoding: .utf8)) != nil else {
                return nil
            }
            return txtURL
        }
    }

    @MainActor
    func previewClipItem(_ item: ClipFeedItem) {
        if case .image(let image) = item, !FileManager.default.fileExists(atPath: image.fileURL.path) {
            Task { @MainActor [weak self] in
                guard let self, let url = await self.ensureImageFile(for: image) else { return }
                Self.toggleQuickLook(url)
            }
            return
        }
        guard let url = quickLookURL(for: item) else { return }
        Self.toggleQuickLook(url)
    }

    @MainActor
    static func toggleQuickLook(_ url: URL) {
        if QuickLookPreview.currentURL?.standardizedFileURL == url.standardizedFileURL {
            QuickLookPreview.close()
        } else {
            QuickLookPreview.present(url)
        }
    }

    static func quickLookFileName(_ raw: String, fallback: String) -> String {
        let cleaned = raw
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._- ")).inverted)
            .joined(separator: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let clipped = String(cleaned.prefix(40)).trimmingCharacters(in: .whitespaces)
        return clipped.isEmpty ? fallback : clipped
    }

    // MARK: - Encoding helpers

    static func convertToPNG(_ data: Data) -> Data? {
        NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
