import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fetched Open Graph / HTML metadata and pre-sized preview images for a URL.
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

/// Persistent RAM + disk cache for rich link previews (`og:title`, `og:description`,
/// `og:image`, and site favicons). Fetches run off-main-thread with strict byte
/// caps, timeouts, and local/private-host filtering; the phone does no work.
final class LinkPreviewCache: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = LinkPreviewCache()

    private struct DiskEntry: Codable {
        let schemaVersion: Int?
        let urlString: String
        let title: String?
        let description: String?
        let siteName: String?
        let imageFilename: String?
        let iconFilename: String?
        let fetchedAt: Date
        let failed: Bool
    }

    private final class CacheBox: NSObject {
        let preview: LinkPreview?
        let failedAt: Date?
        init(preview: LinkPreview) {
            self.preview = preview
            self.failedAt = nil
        }
        init(failedAt: Date) {
            self.preview = nil
            self.failedAt = failedAt
        }
    }

    private static let currentSchemaVersion = 2
    private static let successTTL: TimeInterval = 7 * 24 * 3600
    private static let failureTTL: TimeInterval = 30 * 60
    private static let maxDiskEntries = 100
    private static let maxHtmlBytes = 256 * 1024
    private static let maxImageBytes = 5 * 1024 * 1024
    private static let maxIconBytes = 512 * 1024
    private static let bannerMaxPixelSize = 720
    private static let thumbMaxPixelSize = 180
    private static let iconMaxPixelSize = 64
    private static let crawlerUserAgent = "facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)"
    private static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    private let cacheDir: URL
    private let queue = DispatchQueue(label: "in.sj010.adbble.linkpreview", qos: .utility)
    private let memoryCache = NSCache<NSString, CacheBox>()
    private var inFlightURLs: Set<String> = []
    private var updateCallbacks: [String: [() -> Void]] = [:]
    private var diskEntries: [String: DiskEntry] = [:]
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 12
        config.httpMaximumConnectionsPerHost = 2
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    override private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        cacheDir = caches
            .appendingPathComponent("in.sj010.adbble.mac", isDirectory: true)
            .appendingPathComponent("LinkPreviews", isDirectory: true)
        super.init()
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        memoryCache.countLimit = 96
    }

    // MARK: - Public API

    /// Fast RAM lookup safe to call inside SwiftUI `body` on scroll frames.
    /// Never hashes or blocks on disk/queue I/O.
    func memoryCachedPreview(for url: URL) -> LinkPreview? {
        memoryCache.object(forKey: url.absoluteString as NSString)?.preview
    }

    /// Returns a cached preview from RAM or disk if fresh, without starting a fetch.
    func cachedPreview(for url: URL) -> LinkPreview? {
        if let boxed = memoryCache.object(forKey: url.absoluteString as NSString) {
            return boxed.preview
        }
        guard Self.isFetchablePublicURL(url) else { return nil }
        let key = Self.cacheKey(for: url)
        return queue.sync {
            loadFreshDiskPreviewLocked(for: url, key: key)
        }
    }

    /// Ensures metadata is loaded into RAM (from disk or network) and calls
    /// `onUpdate` on the main queue when new data becomes ready in RAM.
    func ensurePreview(for url: URL, onUpdate: @escaping () -> Void) {
        let rawKey = url.absoluteString as NSString
        if let boxed = memoryCache.object(forKey: rawKey) {
            if boxed.preview != nil { return }
            if let failedAt = boxed.failedAt, Date().timeIntervalSince(failedAt) < Self.failureTTL {
                return
            }
        }
        guard Self.isFetchablePublicURL(url) else { return }

        queue.async { [weak self] in
            guard let self else { return }
            let urlString = url.absoluteString
            let key = Self.cacheKey(for: url)

            if self.loadFreshDiskPreviewLocked(for: url, key: key) != nil {
                DispatchQueue.main.async { onUpdate() }
                return
            }
            if let entry = self.loadDiskEntryLocked(key: key),
               entry.schemaVersion == Self.currentSchemaVersion,
               entry.failed,
               Date().timeIntervalSince(entry.fetchedAt) < Self.failureTTL {
                self.memoryCache.setObject(CacheBox(failedAt: entry.fetchedAt), forKey: rawKey)
                return
            }
            if self.inFlightURLs.contains(urlString) {
                self.updateCallbacks[urlString, default: []].append(onUpdate)
                return
            }
            self.inFlightURLs.insert(urlString)
            self.updateCallbacks[urlString] = [onUpdate]

            Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                let fetched = await self.fetchAndStore(url: url, key: key)
                await MainActor.run {
                    let callbacks = self.queue.sync { () -> [() -> Void] in
                        _ = self.inFlightURLs.remove(urlString)
                        return self.updateCallbacks.removeValue(forKey: urlString) ?? []
                    }
                    if fetched != nil {
                        callbacks.forEach { $0() }
                    }
                }
            }
        }
    }

    // MARK: - Redirect Validation

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let url = request.url, Self.isFetchablePublicURL(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    // MARK: - Disk Lookup

    private func loadDiskEntryLocked(key: String) -> DiskEntry? {
        if let cached = diskEntries[key] { return cached }
        let metaURL = cacheDir.appendingPathComponent("\(key).json")
        guard let data = try? Data(contentsOf: metaURL),
              let entry = try? JSONDecoder().decode(DiskEntry.self, from: data)
        else { return nil }
        diskEntries[key] = entry
        return entry
    }

    private func loadFreshDiskPreviewLocked(for url: URL, key: String) -> LinkPreview? {
        guard let entry = loadDiskEntryLocked(key: key),
              entry.schemaVersion == Self.currentSchemaVersion,
              !entry.failed
        else { return nil }
        guard Date().timeIntervalSince(entry.fetchedAt) < Self.successTTL else {
            removeEntryFilesLocked(key: key, entry: entry)
            return nil
        }
        let imgURL = entry.imageFilename.map { cacheDir.appendingPathComponent($0) }
        let img = imgURL.flatMap { NSImage(contentsOf: $0) }
        let thumb = imgURL.flatMap { Self.loadThumbnail(at: $0, maxPixelSize: Self.thumbMaxPixelSize) } ?? img
        let ico = entry.iconFilename.flatMap { NSImage(contentsOf: cacheDir.appendingPathComponent($0)) }
        let preview = LinkPreview(
            url: url,
            title: entry.title,
            description: entry.description,
            siteName: entry.siteName,
            image: img,
            thumbnail: thumb,
            icon: ico,
            fetchedAt: entry.fetchedAt
        )
        memoryCache.setObject(CacheBox(preview: preview), forKey: url.absoluteString as NSString)
        return preview
    }

    private func removeEntryFilesLocked(key: String, entry: DiskEntry) {
        diskEntries.removeValue(forKey: key)
        try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent("\(key).json"))
        if let img = entry.imageFilename {
            try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(img))
        }
        if let ico = entry.iconFilename {
            try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(ico))
        }
    }

    // MARK: - Fetch Pipeline

    private func fetchAndStore(url: URL, key: String) async -> LinkPreview? {
        var chosenFinalURL: URL?
        var chosenParsed: HeadParser.Result?

        for ua in [Self.crawlerUserAgent, Self.browserUserAgent] {
            guard let (headHTML, finalURL) = await fetchHTMLHead(url: url, userAgent: ua) else {
                continue
            }
            let parsed = HeadParser.parse(html: headHTML, baseURL: finalURL)
            if parsed.title != nil || parsed.imageURL != nil {
                chosenFinalURL = finalURL
                chosenParsed = parsed
                break
            }
            if chosenParsed == nil && (parsed.description != nil || parsed.iconURL != nil) {
                chosenFinalURL = finalURL
                chosenParsed = parsed
            }
        }

        guard let finalURL = chosenFinalURL, let parsed = chosenParsed else {
            saveFailureMarker(url: url, key: key)
            return nil
        }

        async let bannerDataTask: (Data, String)? = {
            guard let imgURL = parsed.imageURL, Self.isFetchablePublicURL(imgURL) else { return nil }
            return await self.downloadDownscaledImage(
                url: imgURL,
                maxDownloadBytes: Self.maxImageBytes,
                maxPixelSize: Self.bannerMaxPixelSize,
                preferOpaqueJPEG: true
            )
        }()

        async let iconDataTask: (Data, String)? = {
            let candidates = [parsed.iconURL, Self.defaultFaviconURL(for: finalURL)].compactMap { $0 }
            for candidate in candidates where Self.isFetchablePublicURL(candidate) {
                if let downloaded = await self.downloadDownscaledImage(
                    url: candidate,
                    maxDownloadBytes: Self.maxIconBytes,
                    maxPixelSize: Self.iconMaxPixelSize,
                    preferOpaqueJPEG: false
                ) {
                    return downloaded
                }
            }
            return nil
        }()

        let bannerResult = await bannerDataTask
        let iconResult = await iconDataTask

        let now = Date()
        var imageFilename: String?
        var imageObj: NSImage?
        var thumbObj: NSImage?
        if let (data, ext) = bannerResult {
            let name = "\(key)_img.\(ext)"
            let dest = cacheDir.appendingPathComponent(name)
            if (try? data.write(to: dest, options: .atomic)) != nil {
                imageFilename = name
                imageObj = NSImage(data: data)
                thumbObj = Self.loadThumbnail(from: data, maxPixelSize: Self.thumbMaxPixelSize) ?? imageObj
            }
        }

        var iconFilename: String?
        var iconObj: NSImage?
        if let (data, ext) = iconResult {
            let name = "\(key)_ico.\(ext)"
            let dest = cacheDir.appendingPathComponent(name)
            if (try? data.write(to: dest, options: .atomic)) != nil {
                iconFilename = name
                iconObj = NSImage(data: data)
            }
        }

        let diskEntry = DiskEntry(
            schemaVersion: Self.currentSchemaVersion,
            urlString: url.absoluteString,
            title: parsed.title,
            description: parsed.description,
            siteName: parsed.siteName,
            imageFilename: imageFilename,
            iconFilename: iconFilename,
            fetchedAt: now,
            failed: false
        )

        queue.sync {
            diskEntries[key] = diskEntry
            if let encoded = try? JSONEncoder().encode(diskEntry) {
                try? encoded.write(to: cacheDir.appendingPathComponent("\(key).json"), options: .atomic)
            }
            pruneOverflowLocked()
        }

        let preview = LinkPreview(
            url: url,
            title: parsed.title,
            description: parsed.description,
            siteName: parsed.siteName,
            image: imageObj,
            thumbnail: thumbObj,
            icon: iconObj,
            fetchedAt: now
        )
        memoryCache.setObject(CacheBox(preview: preview), forKey: url.absoluteString as NSString)
        return preview
    }

    private func saveFailureMarker(url: URL, key: String) {
        let now = Date()
        memoryCache.setObject(CacheBox(failedAt: now), forKey: url.absoluteString as NSString)
        let entry = DiskEntry(
            schemaVersion: Self.currentSchemaVersion,
            urlString: url.absoluteString,
            title: nil,
            description: nil,
            siteName: nil,
            imageFilename: nil,
            iconFilename: nil,
            fetchedAt: now,
            failed: true
        )
        queue.sync {
            diskEntries[key] = entry
            if let encoded = try? JSONEncoder().encode(entry) {
                try? encoded.write(to: cacheDir.appendingPathComponent("\(key).json"), options: .atomic)
            }
        }
    }

    private func fetchHTMLHead(url: URL, userAgent: String) async -> (String, URL)? {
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

    private func downloadDownscaledImage(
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

    private func pruneOverflowLocked() {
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

    private static func cacheKey(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(24).description
    }

    private static func defaultFaviconURL(for pageURL: URL) -> URL? {
        var comps = URLComponents()
        comps.scheme = pageURL.scheme
        comps.host = pageURL.host
        comps.port = pageURL.port
        comps.path = "/favicon.ico"
        return comps.url
    }

    private static func decodeHTML(_ data: Data) -> String? {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func loadThumbnail(at url: URL, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnailImage(from: source, maxPixelSize: maxPixelSize)
    }

    private static func loadThumbnail(from data: Data, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnailImage(from: source, maxPixelSize: maxPixelSize)
    }

    private static func thumbnailImage(from source: CGImageSource, maxPixelSize: Int) -> NSImage? {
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

    private static func downscaleImageData(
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

// MARK: - Lightweight HTML <head> Parser

private enum HeadParser {
    struct Result {
        var title: String?
        var description: String?
        var siteName: String?
        var imageURL: URL?
        var iconURL: URL?
    }

    private static let metaRegex = try! NSRegularExpression(
        pattern: #"<meta\b([^>]*?)>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let linkRegex = try! NSRegularExpression(
        pattern: #"<link\b([^>]*?)>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let titleRegex = try! NSRegularExpression(
        pattern: #"<title\b[^>]*>(.*?)</title>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let attrRegex = try! NSRegularExpression(
        pattern: #"([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#,
        options: []
    )

    static func parse(html: String, baseURL: URL) -> Result {
        let headSlice: String
        if let endRange = html.range(of: "</head>", options: .caseInsensitive) {
            headSlice = String(html[..<endRange.upperBound])
        } else {
            headSlice = html
        }

        var metaByKey: [String: String] = [:]
        let nsHead = headSlice as NSString
        let fullRange = NSRange(location: 0, length: nsHead.length)

        for match in metaRegex.matches(in: headSlice, range: fullRange) {
            let attrs = parseAttributes(nsHead.substring(with: match.range(at: 1)))
            guard let content = attrs["content"].map(cleanText), !content.isEmpty else { continue }
            if let prop = attrs["property"]?.lowercased(), !prop.isEmpty, metaByKey[prop] == nil {
                metaByKey[prop] = content
            }
            if let name = attrs["name"]?.lowercased(), !name.isEmpty, metaByKey[name] == nil {
                metaByKey[name] = content
            }
            if let itemprop = attrs["itemprop"]?.lowercased(), !itemprop.isEmpty, metaByKey["itemprop:\(itemprop)"] == nil {
                metaByKey["itemprop:\(itemprop)"] = content
            }
        }

        var titleTag: String?
        if let titleMatch = titleRegex.firstMatch(in: headSlice, range: fullRange) {
            let candidate = cleanText(nsHead.substring(with: titleMatch.range(at: 1)))
            if !candidate.isEmpty { titleTag = candidate }
        }

        var bestIconURL: URL?
        var bestIconScore = -1
        for match in linkRegex.matches(in: headSlice, range: fullRange) {
            let attrs = parseAttributes(nsHead.substring(with: match.range(at: 1)))
            guard let relRaw = attrs["rel"]?.lowercased(),
                  let hrefRaw = attrs["href"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !hrefRaw.isEmpty
            else { continue }

            let relTokens = Set(relRaw.split(whereSeparator: \.isWhitespace).map(String.init))
            let score: Int
            if relTokens.contains("apple-touch-icon") || relTokens.contains("apple-touch-icon-precomposed") {
                score = 3
            } else if relTokens.contains("icon") {
                score = hrefRaw.lowercased().hasSuffix(".svg") ? 1 : 2
            } else {
                continue
            }

            if score > bestIconScore, let resolved = resolveURL(hrefRaw, baseURL: baseURL) {
                bestIconScore = score
                bestIconURL = resolved
            }
        }

        let title = metaByKey["og:title"]
            ?? metaByKey["twitter:title"]
            ?? metaByKey["itemprop:name"]
            ?? titleTag

        let description = metaByKey["og:description"]
            ?? metaByKey["twitter:description"]
            ?? metaByKey["description"]
            ?? metaByKey["itemprop:description"]

        let siteName = metaByKey["og:site_name"] ?? metaByKey["application-name"]

        let rawImage = metaByKey["og:image:secure_url"]
            ?? metaByKey["og:image"]
            ?? metaByKey["og:image:url"]
            ?? metaByKey["twitter:image"]
            ?? metaByKey["twitter:image:src"]
            ?? metaByKey["itemprop:image"]
        let imageURL = rawImage.flatMap { resolveURL($0, baseURL: baseURL) }

        return Result(
            title: title,
            description: description,
            siteName: siteName,
            imageURL: imageURL,
            iconURL: bestIconURL
        )
    }

    private static func parseAttributes(_ raw: String) -> [String: String] {
        let ns = raw as NSString
        var out: [String: String] = [:]
        for match in attrRegex.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: match.range(at: 1)).lowercased()
            let valRange = [2, 3, 4]
                .map { match.range(at: $0) }
                .first { $0.location != NSNotFound }
            if let valRange {
                out[name] = ns.substring(with: valRange)
            }
        }
        return out
    }

    private static func resolveURL(_ raw: String, baseURL: URL) -> URL? {
        let unescaped = decodeEntities(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !unescaped.isEmpty, !unescaped.hasPrefix("data:") else { return nil }
        return URL(string: unescaped, relativeTo: baseURL)?.absoluteURL
    }

    private static func cleanText(_ raw: String) -> String {
        let unescaped = decodeEntities(raw)
        let collapsed = unescaped.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")

        let pattern = #"&#(x[0-9a-fA-F]+|[0-9]+);"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return out }
        let matches = regex.matches(in: out, range: NSRange(location: 0, length: (out as NSString).length))
        for match in matches.reversed() {
            let fullRange = match.range(at: 0)
            let code = (out as NSString).substring(with: match.range(at: 1))
            let scalarVal: UInt32? = code.hasPrefix("x") || code.hasPrefix("X")
                ? UInt32(code.dropFirst(), radix: 16)
                : UInt32(code, radix: 10)
            if let scalarVal, let scalar = UnicodeScalar(scalarVal),
               let swiftRange = Range(fullRange, in: out) {
                out.replaceSubrange(swiftRange, with: String(scalar))
            }
        }
        return out
    }
}
