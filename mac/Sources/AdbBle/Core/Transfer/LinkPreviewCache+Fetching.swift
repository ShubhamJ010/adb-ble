import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension LinkPreviewCache {
    func fetchHTMLHead(url: URL, userAgent: String) async -> (String, URL)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml;q=0.9,*/*;q=0.1", forHTTPHeaderField: "Accept")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        do {
            let (bytes, response) = try await session.bytes(for: req)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode)
            else { return nil }

            if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
               !contentType.isEmpty,
               !contentType.contains("html") && !contentType.contains("xhtml") {
                return nil
            }

            let finalURL = http.url ?? url
            guard Self.isFetchablePublicURL(finalURL) else { return nil }

            var buffer = Data()
            buffer.reserveCapacity(32 * 1024)
            let headCloseNeedle = Data("</head>".utf8)
            var checkCounter = 0

            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= Self.maxHtmlBytes {
                    break
                }
                checkCounter += 1
                if checkCounter >= 512 {
                    checkCounter = 0
                    if let tail = Self.decodeHTML(buffer.suffix(min(buffer.count, 1024))),
                       tail.range(of: "</head>", options: .caseInsensitive) != nil {
                        break
                    }
                    if buffer.count > 256,
                       buffer.range(of: headCloseNeedle, options: [], in: max(0, buffer.count - 540)..<buffer.count) != nil {
                        break
                    }
                }
            }

            guard let html = Self.decodeHTML(buffer) else { return nil }
            return (html, finalURL)
        } catch {
            return nil
        }
    }

    func downloadDownscaledImage(
        url: URL,
        maxDownloadBytes: Int,
        maxPixelSize: Int,
        preferOpaqueJPEG: Bool
    ) async -> (Data, String)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        req.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")

        do {
            let (bytes, response) = try await session.bytes(for: req)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode)
            else { return nil }

            if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
               !contentType.isEmpty,
               !contentType.hasPrefix("image/") && !contentType.contains("octet-stream") {
                return nil
            }
            if http.expectedContentLength > Int64(maxDownloadBytes) {
                return nil
            }

            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxDownloadBytes {
                    return nil
                }
            }
            guard !data.isEmpty else { return nil }
            return Self.downscaleImageData(data, maxPixelSize: maxPixelSize, preferOpaqueJPEG: preferOpaqueJPEG)
        } catch {
            return nil
        }
    }

    func pruneOverflowLocked() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return }

        let jsonFiles = urls.filter { $0.pathExtension == "json" }
        guard jsonFiles.count > Self.maxDiskEntries else { return }

        let sorted = jsonFiles.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }

        let excess = jsonFiles.count - Self.maxDiskEntries
        for url in sorted.prefix(excess) {
            let key = url.deletingPathExtension().lastPathComponent
            if let entry = loadDiskEntryLocked(key: key) {
                removeEntryFilesLocked(key: key, entry: entry)
            } else {
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: - Helpers

    static func cacheKey(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(24).description
    }

    static func defaultFaviconURL(for pageURL: URL) -> URL? {
        var comps = URLComponents()
        comps.scheme = pageURL.scheme
        comps.host = pageURL.host
        comps.port = pageURL.port
        comps.path = "/favicon.ico"
        return comps.url
    }

    static func decodeHTML(_ data: Data) -> String? {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    static func loadThumbnail(at url: URL, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnailImage(from: source, maxPixelSize: maxPixelSize)
    }

    static func loadThumbnail(from data: Data, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnailImage(from: source, maxPixelSize: maxPixelSize)
    }

    static func thumbnailImage(from source: CGImageSource, maxPixelSize: Int) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgThumb, size: NSSize(width: cgThumb.width, height: cgThumb.height))
    }

    static func downscaleImageData(
        _ data: Data,
        maxPixelSize: Int,
        preferOpaqueJPEG: Bool
    ) -> (Data, String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              cgImage.width >= 8, cgImage.height >= 8
        else { return nil }

        let alpha = cgImage.alphaInfo
        let hasAlpha = alpha != .none && alpha != .noneSkipFirst && alpha != .noneSkipLast
        let useJPEG = preferOpaqueJPEG && !hasAlpha

        let out = NSMutableData()
        let typeIdentifier = (useJPEG ? UTType.jpeg : UTType.png).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(out, typeIdentifier, 1, nil) else { return nil }

        let props: [CFString: Any] = useJPEG ? [kCGImageDestinationLossyCompressionQuality: 0.82] : [:]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (out as Data, useJPEG ? "jpg" : "png")
    }

    /// Blocks loopback, link-local, `.local`, and RFC1918 / ULA private hosts so
    /// copying internal dev URLs never triggers unsolicited fetches.
    static func isFetchablePublicURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = url.host?.lowercased(), !rawHost.isEmpty
        else { return false }

        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") || host == "0.0.0.0" {
            return false
        }
        if host == "::1" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
            return false
        }

        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) {
            let (a, b) = (octets[0], octets[1])
            if a == 127 || a == 10 || a == 0 { return false }
            if a == 169 && b == 254 { return false }
            if a == 172 && (16...31).contains(b) { return false }
            if a == 192 && b == 168 { return false }
            if a == 100 && (64...127).contains(b) { return false }
        }
        return true
    }
}
