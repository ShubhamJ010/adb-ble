import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension LinkPreviewCache {
    struct DiskEntry: Codable {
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

    final class CacheBox: NSObject {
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

    func loadDiskEntryLocked(key: String) -> DiskEntry? {
        if let cached = diskEntries[key] { return cached }
        let metaURL = cacheDir.appendingPathComponent("\(key).json")
        guard let data = try? Data(contentsOf: metaURL),
              let entry = try? JSONDecoder().decode(DiskEntry.self, from: data)
        else { return nil }
        diskEntries[key] = entry
        return entry
    }

    func loadFreshDiskPreviewLocked(for url: URL, key: String) -> LinkPreview? {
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

    func removeEntryFilesLocked(key: String, entry: DiskEntry) {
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

    func fetchAndStore(url: URL, key: String) async -> LinkPreview? {
        guard let (finalURL, parsed) = await selectHead(url: url) else {
            saveFailureMarker(url: url, key: key)
            return nil
        }

        async let bannerDataTask = downloadBannerData(parsed: parsed, url: finalURL)
        async let iconDataTask = downloadIconData(parsed: parsed, url: finalURL)
        let bannerResult = await bannerDataTask
        let iconResult = await iconDataTask

        let now = Date()
        var imageObj: NSImage?
        var thumbObj: NSImage?
        let imageFilename = writeAuxiliaryData(bannerResult, key: key, suffix: "img")
        if let imageFilename, let data = bannerResult?.0 {
            imageObj = NSImage(data: data)
            thumbObj = Self.loadThumbnail(from: data, maxPixelSize: Self.thumbMaxPixelSize) ?? imageObj
        }
        var iconObj: NSImage?
        let iconFilename = writeAuxiliaryData(iconResult, key: key, suffix: "ico")
        if let iconFilename, let data = iconResult?.0 {
            iconObj = NSImage(data: data)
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

    func saveFailureMarker(url: URL, key: String) {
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



    private func selectHead(url: URL) async -> (URL, HeadParser.Result)? {
        var chosenFinalURL: URL?
        var chosenParsed: HeadParser.Result?
        for ua in [Self.crawlerUserAgent, Self.browserUserAgent] {
            guard let (headHTML, finalURL) = await fetchHTMLHead(url: url, userAgent: ua) else {
                continue
            }
            let parsed = HeadParser.parse(html: headHTML, baseURL: finalURL)
            if parsed.title != nil || parsed.imageURL != nil {
                return (finalURL, parsed)
            }
            if chosenParsed == nil && (parsed.description != nil || parsed.iconURL != nil) {
                chosenFinalURL = finalURL
                chosenParsed = parsed
            }
        }
        guard let chosenFinalURL, let chosenParsed else { return nil }
        return (chosenFinalURL, chosenParsed)
    }

    private func downloadBannerData(
        parsed: HeadParser.Result, url: URL
    ) async -> (Data, String)? {
        guard let imgURL = parsed.imageURL, Self.isFetchablePublicURL(imgURL) else { return nil }
        return await downloadDownscaledImage(
            url: imgURL,
            maxDownloadBytes: Self.maxImageBytes,
            maxPixelSize: Self.bannerMaxPixelSize,
            preferOpaqueJPEG: true
        )
    }

    private func downloadIconData(
        parsed: HeadParser.Result, url: URL
    ) async -> (Data, String)? {
        let candidates = [parsed.iconURL, Self.defaultFaviconURL(for: url)].compactMap { $0 }
        for candidate in candidates where Self.isFetchablePublicURL(candidate) {
            if let downloaded = await downloadDownscaledImage(
                url: candidate,
                maxDownloadBytes: Self.maxIconBytes,
                maxPixelSize: Self.iconMaxPixelSize,
                preferOpaqueJPEG: false
            ) {
                return downloaded
            }
        }
        return nil
    }

    private func writeAuxiliaryData(
        _ result: (Data, String)?, key: String, suffix: String
    ) -> String? {
        guard let (data, ext) = result else { return nil }
        let name = "\(key)_\(suffix).\(ext)"
        let dest = cacheDir.appendingPathComponent(name)
        guard (try? data.write(to: dest, options: .atomic)) != nil else { return nil }
        return name
    }

}
