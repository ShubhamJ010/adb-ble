import AppKit
import Foundation

/// Persistent on-disk cache for Android app icons, contact photos, and notification
/// BigPicture images. Stores icons in `~/Library/Caches/in.sj010.adbble.mac/AppIcons/`
/// with versionCode invalidation and 30-day eviction.
final class IconCache {
    static let shared = IconCache()

    struct ManifestEntry: Codable {
        let pkg: String
        let label: String
        let versionCode: Int64
        let fetchedAt: Date
    }

    private let appIconsDir: URL
    private let spotlightIconsDir: URL
    private let contactPhotosDir: URL
    private let notifImagesDir: URL
    private let albumArtDir: URL
    private let manifestURL: URL
    private let queue = DispatchQueue(label: "in.sj010.adbble.iconcache", qos: .utility)
    private var manifest: [String: ManifestEntry] = [:]
    /// Coalesces concurrent fetches of the same path (all state guarded by `queue`).
    private var inFlightFetches: [String: Task<Data?, Never>] = [:]
    struct MarbleIconData {
        let image: NSImage
        let mainColor: NSColor
        let strippedBackground: Bool
    }

    private var nsImageCache: [String: NSImage] = [:]
    private var marbleIconCache: [String: MarbleIconData] = [:]
    /// Fired on the main queue whenever an app icon PNG is stored (single or sprite batch).
    var onAppIconStored: ((String) -> Void)?
    /// Decoded contact photos / notification images, so SwiftUI row bodies do not
    /// re-read PNGs from disk on every render pass.
    private let imageMemoryCache = NSCache<NSString, NSImage>()

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let root = caches.appendingPathComponent("in.sj010.adbble.mac", isDirectory: true)
        appIconsDir = root.appendingPathComponent("AppIcons", isDirectory: true)
        spotlightIconsDir = root.appendingPathComponent("SpotlightIcons", isDirectory: true)
        contactPhotosDir = root.appendingPathComponent("ContactPhotos", isDirectory: true)
        notifImagesDir = root.appendingPathComponent("NotifImages", isDirectory: true)
        albumArtDir = root.appendingPathComponent("AlbumArt", isDirectory: true)
        manifestURL = appIconsDir.appendingPathComponent("manifest.json")

        try? FileManager.default.createDirectory(at: appIconsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: spotlightIconsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: contactPhotosDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: notifImagesDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: albumArtDir, withIntermediateDirectories: true)
        imageMemoryCache.countLimit = 256
        loadManifest()
    }

    private func loadManifest() {
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode([String: ManifestEntry].self, from: data)
        else { return }
        manifest = decoded
    }

    private func saveManifest() {
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }

    private static func hexKey(_ hash: UInt16) -> String {
        String(format: "%04x", hash)
    }

    /// Returns cached icon file URL if present and matching `expectedVersion` (when > 0).
    func cachedIconURL(for hash: UInt16, expectedVersion: Int64 = 0) -> URL? {
        queue.sync {
            let key = Self.hexKey(hash)
            let fileURL = appIconsDir.appendingPathComponent("\(key).png")
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
            if expectedVersion > 0, let entry = manifest[key], entry.versionCode != expectedVersion {
                return nil
            }
            return fileURL
        }
    }

    /// Returns cached `NSImage` for UI rows.
    func cachedAppIconImage(for hash: UInt16) -> NSImage? {
        queue.sync {
            let key = Self.hexKey(hash)
            if let img = nsImageCache[key] { return img }
            let url = appIconsDir.appendingPathComponent("\(key).png")
            guard let img = NSImage(contentsOf: url) else { return nil }
            nsImageCache[key] = img
            return img
        }
    }

    /// Returns the extracted primary chromatic color for an app icon, if cached.
    func cachedAppPrimaryColor(for hash: UInt16) -> NSColor? {
        cachedMarbleAppIcon(for: hash)?.mainColor
    }

    /// Returns a processed icon with any outer white background removed and its
    /// dominant chromatic color extracted for marble badge rendering.
    func cachedMarbleAppIcon(for hash: UInt16) -> MarbleIconData? {
        queue.sync {
            let key = Self.hexKey(hash)
            if let cached = marbleIconCache[key] { return cached }
            let source: NSImage
            if let img = nsImageCache[key] {
                source = img
            } else {
                let url = appIconsDir.appendingPathComponent("\(key).png")
                guard let img = NSImage(contentsOf: url) else { return nil }
                nsImageCache[key] = img
                source = img
            }
            let processed = Self.buildMarbleIconData(from: source)
            marbleIconCache[key] = processed
            return processed
        }
    }

    private static func buildMarbleIconData(from image: NSImage) -> MarbleIconData {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return MarbleIconData(image: image, mainColor: .systemBlue, strippedBackground: false)
        }
        let width = min(max(cgImage.width, 1), 96)
        let height = min(max(cgImage.height, 1), 96)
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)

        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return MarbleIconData(image: image, mainColor: .systemBlue, strippedBackground: false)
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let mainColor = dominantChromaticColor(pixels: pixels, count: width * height)
        let stripped = stripOuterWhiteBackground(pixels: &pixels, width: width, height: height)

        guard stripped, let outCG = ctx.makeImage() else {
            return MarbleIconData(image: image, mainColor: mainColor, strippedBackground: false)
        }
        let outImage = NSImage(cgImage: outCG, size: NSSize(width: width, height: height))
        return MarbleIconData(image: outImage, mainColor: mainColor, strippedBackground: true)
    }

    private static func dominantChromaticColor(pixels: [UInt8], count: Int) -> NSColor {
        let bucketCount = 24
        var weights = [Double](repeating: 0, count: bucketCount)
        var sumR = [Double](repeating: 0, count: bucketCount)
        var sumG = [Double](repeating: 0, count: bucketCount)
        var sumB = [Double](repeating: 0, count: bucketCount)

        for i in 0..<count {
            let base = i * 4
            let a = Double(pixels[base + 3]) / 255.0
            guard a > 0.5 else { continue }
            // Un-premultiply
            let r = min(1.0, Double(pixels[base]) / 255.0 / a)
            let g = min(1.0, Double(pixels[base + 1]) / 255.0 / a)
            let b = min(1.0, Double(pixels[base + 2]) / 255.0 / a)

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            guard maxC > 0.15, delta > 0.14 else { continue }
            let sat = delta / maxC
            guard sat > 0.2 else { continue }

            var hue: Double
            if maxC == r {
                hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == g {
                hue = (b - r) / delta + 2
            } else {
                hue = (r - g) / delta + 4
            }
            if hue < 0 { hue += 6 }
            let bucket = min(bucketCount - 1, Int((hue / 6.0) * Double(bucketCount)))
            let weight = sat * sat * a
            weights[bucket] += weight
            sumR[bucket] += r * weight
            sumG[bucket] += g * weight
            sumB[bucket] += b * weight
        }

        var best = -1
        var bestWeight = 0.0
        for b in 0..<bucketCount where weights[b] > bestWeight {
            bestWeight = weights[b]
            best = b
        }
        guard best >= 0, bestWeight > 0 else {
            return .controlAccentColor
        }
        return NSColor(
            srgbRed: sumR[best] / bestWeight,
            green: sumG[best] / bestWeight,
            blue: sumB[best] / bestWeight,
            alpha: 1.0
        )
    }

    /// Flood-fills from the perimeter through transparent and near-white pixels,
    /// turning exterior white backgrounds transparent while preserving interior whites.
    private static func stripOuterWhiteBackground(pixels: inout [UInt8], width: Int, height: Int) -> Bool {
        let total = width * height
        var visited = [Bool](repeating: false, count: total)
        var clearedWhite = [Bool](repeating: false, count: total)
        var queue = [Int]()
        queue.reserveCapacity(total / 2)

        func isTraversable(_ idx: Int) -> (ok: Bool, isWhite: Bool) {
            let base = idx * 4
            let a = pixels[base + 3]
            if a < 32 { return (true, false) }
            let af = Double(a) / 255.0
            let r = min(255.0, Double(pixels[base]) / af)
            let g = min(255.0, Double(pixels[base + 1]) / af)
            let b = min(255.0, Double(pixels[base + 2]) / af)
            let minC = min(r, min(g, b))
            let maxC = max(r, max(g, b))
            let isWhite = minC > 212 && (maxC - minC) < 36
            return (isWhite, isWhite)
        }

        func enqueue(_ x: Int, _ y: Int) {
            let idx = y * width + x
            guard !visited[idx] else { return }
            let check = isTraversable(idx)
            guard check.ok else { return }
            visited[idx] = true
            if check.isWhite { clearedWhite[idx] = true }
            queue.append(idx)
        }

        for x in 0..<width {
            enqueue(x, 0)
            enqueue(x, height - 1)
        }
        for y in 0..<height {
            enqueue(0, y)
            enqueue(width - 1, y)
        }

        var head = 0
        while head < queue.count {
            let idx = queue[head]
            head += 1
            let x = idx % width
            let y = idx / width
            if x > 0 { enqueue(x - 1, y) }
            if x + 1 < width { enqueue(x + 1, y) }
            if y > 0 { enqueue(x, y - 1) }
            if y + 1 < height { enqueue(x, y + 1) }
        }

        var whiteCount = 0
        for idx in 0..<total where clearedWhite[idx] {
            whiteCount += 1
            let base = idx * 4
            pixels[base] = 0
            pixels[base + 1] = 0
            pixels[base + 2] = 0
            pixels[base + 3] = 0
        }

        // Only consider it a white-background icon if a meaningful region was cleared
        guard whiteCount > total / 16 else { return false }

        // Softly feather 1px anti-aliased fringe adjacent to cleared white pixels
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let idx = y * width + x
                guard !visited[idx] else { continue }
                let touchesCleared =
                    clearedWhite[idx - 1] || clearedWhite[idx + 1] ||
                    clearedWhite[idx - width] || clearedWhite[idx + width]
                guard touchesCleared else { continue }
                let base = idx * 4
                let a = Double(pixels[base + 3])
                guard a > 0 else { continue }
                let af = a / 255.0
                let r = min(255.0, Double(pixels[base]) / af)
                let g = min(255.0, Double(pixels[base + 1]) / af)
                let b = min(255.0, Double(pixels[base + 2]) / af)
                let minC = min(r, min(g, b))
                let maxC = max(r, max(g, b))
                if minC > 180 && (maxC - minC) < 48 {
                    let scale = max(0.2, 1.0 - (minC - 180.0) / 75.0)
                    pixels[base] = UInt8(Double(pixels[base]) * scale)
                    pixels[base + 1] = UInt8(Double(pixels[base + 1]) * scale)
                    pixels[base + 2] = UInt8(Double(pixels[base + 2]) * scale)
                    pixels[base + 3] = UInt8(Double(pixels[base + 3]) * scale)
                }
            }
        }
        return true
    }

    func cachedContactPhotoURL(for hash: String) -> URL? {
        queue.sync {
            let url = contactPhotosDir.appendingPathComponent("\(hash).png")
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    func cachedContactImage(for hash: String) -> NSImage? {
        if let cached = imageMemoryCache.object(forKey: "c:\(hash)" as NSString) {
            return cached
        }
        guard let url = cachedContactPhotoURL(for: hash), let image = NSImage(contentsOf: url) else {
            return nil
        }
        imageMemoryCache.setObject(image, forKey: "c:\(hash)" as NSString)
        return image
    }

    func cachedNotifImage(for key: String) -> NSImage? {
        if let cached = imageMemoryCache.object(forKey: "n:\(key)" as NSString) {
            return cached
        }
        guard let url = cachedNotifImageURL(for: key), let image = NSImage(contentsOf: url) else {
            return nil
        }
        imageMemoryCache.setObject(image, forKey: "n:\(key)" as NSString)
        return image
    }

    func cachedNotifImageURL(for key: String) -> URL? {
        queue.sync {
            let url = notifImagesDir.appendingPathComponent("\(key).png")
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    func cachedAlbumArtURL(for hash: String) -> URL? {
        queue.sync {
            let url = albumArtDir.appendingPathComponent("\(hash).jpg")
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    func cachedAlbumArtImage(for hash: String) -> NSImage? {
        if let cached = imageMemoryCache.object(forKey: "a:\(hash)" as NSString) {
            return cached
        }
        return queue.sync {
            let url = albumArtDir.appendingPathComponent("\(hash).jpg")
            guard let img = NSImage(contentsOf: url) else { return nil }
            imageMemoryCache.setObject(img, forKey: "a:\(hash)" as NSString)
            return img
        }
    }

    /// Fetches missing/stale icons for the top-5 list in a single `/app/icons` sprite bundle.
    func prefetchBatch(
        apps: [(pkg: String, hash: UInt16, label: String, versionCode: Int64)],
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)? = nil,
        onUpdated: @escaping () -> Void
    ) {
        let missing = queue.sync { () -> [(pkg: String, hash: UInt16, label: String, versionCode: Int64)] in
            apps.filter { app in
                let key = Self.hexKey(app.hash)
                let url = appIconsDir.appendingPathComponent("\(key).png")
                guard FileManager.default.fileExists(atPath: url.path) else { return true }
                if let entry = manifest[key], app.versionCode > 0, entry.versionCode != app.versionCode {
                    return true
                }
                return false
            }
        }
        guard !missing.isEmpty else { return }

        let pkgsQuery = missing.map(\.pkg).joined(separator: ",")
        let encoded = pkgsQuery.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pkgsQuery
        let path = "/app/icons?pkgs=\(encoded)"

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let data = await self.fetchAsset(path: path, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher)
            guard let data, data.count >= 6 else { return }
            let count = self.parseAndStoreSpriteBundle(data, metadata: missing)
            if count > 0 {
                await MainActor.run { onUpdated() }
            }
        }
    }

    /// Fetches a single app icon if not cached, returning its local file URL.
    func ensureAppIcon(
        pkg: String,
        hash: UInt16,
        label: String,
        versionCode: Int64,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)? = nil
    ) async -> URL? {
        if let existing = cachedIconURL(for: hash, expectedVersion: versionCode) {
            return existing
        }
        let key = Self.hexKey(hash)

        let encoded = pkg.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pkg
        let path = "/app/icon?pkg=\(encoded)"
        // Version in the coalesce key: concurrent callers expecting different
        // versions must not share a fetch and stamp the wrong version.
        guard let png = await fetchAsset(path: path, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher, coalesceSuffix: "|v\(versionCode)"),
              png.count > 16
        else { return nil }

        var didWrite = false
        let storedURL = queue.sync {
            let fileURL = appIconsDir.appendingPathComponent("\(key).png")
            // Coalesced caller already stored this fetch; don't rewrite + re-save manifest.
            if FileManager.default.fileExists(atPath: fileURL.path),
               versionCode == 0 || manifest[key]?.versionCode == versionCode {
                return fileURL
            }
            try? png.write(to: fileURL, options: .atomic)
            didWrite = true
            manifest[key] = ManifestEntry(pkg: pkg, label: label, versionCode: versionCode, fetchedAt: Date())
            nsImageCache.removeValue(forKey: key)
            marbleIconCache.removeValue(forKey: key)
            saveManifest()
            return fileURL
        }
        if didWrite, let onAppIconStored {
            DispatchQueue.main.async { onAppIconStored(pkg) }
        }
        return storedURL
    }

    func ensureContactPhoto(
        hash: String,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)? = nil
    ) async -> URL? {
        let encoded = hash.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? hash
        return await fetchAndStore(
            cachedURL: { self.cachedContactPhotoURL(for: hash) },
            path: "/app/contact-photo?hash=\(encoded)",
            destURL: contactPhotosDir.appendingPathComponent("\(hash).png"),
            endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher
        )
    }

    func ensureNotifImage(
        key: String,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)? = nil
    ) async -> URL? {
        let encoded = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key
        return await fetchAndStore(
            cachedURL: { self.cachedNotifImageURL(for: key) },
            path: "/app/notif-image?key=\(encoded)",
            destURL: notifImagesDir.appendingPathComponent("\(key).png"),
            endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher
        )
    }

    func ensureAlbumArt(
        hash: String,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)? = nil
    ) async -> URL? {
        let encoded = hash.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? hash
        return await fetchAndStore(
            cachedURL: { self.cachedAlbumArtURL(for: hash) },
            path: "/app/album-art?hash=\(encoded)",
            destURL: albumArtDir.appendingPathComponent("\(hash).jpg"),
            endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher,
            afterStore: { [weak self] data in
                guard let self else { return }
                if let img = NSImage(data: data) {
                    imageMemoryCache.setObject(img, forKey: "a:\(hash)" as NSString)
                }
                Self.pruneDirectory(albumArtDir, maxFiles: 30)
            }
        )
    }

    /// Shared cached-check -> fetch -> store path for contact photos, notif images,
    /// and album art. Coalesced callers re-check existence under `queue` before
    /// writing, so the same fetch is stored once.
    private func fetchAndStore(
        cachedURL: () -> URL?,
        path: String,
        destURL: URL,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)?,
        afterStore: ((Data) -> Void)? = nil
    ) async -> URL? {
        if let existing = cachedURL() { return existing }
        guard let data = await fetchAsset(
            path: path, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher
        ), data.count > 16 else { return nil }
        return queue.sync {
            if FileManager.default.fileExists(atPath: destURL.path) {
                afterStore?(data)
                return destURL
            }
            do {
                try data.write(to: destURL, options: .atomic)
            } catch {
                return nil
            }
            afterStore?(data)
            return destURL
        }
    }

    private static func pruneDirectory(_ dir: URL, maxFiles: Int) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), urls.count > maxFiles else { return }
        let sorted = urls.sorted {
            let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return d0 > d1
        }
        for u in sorted.dropFirst(maxFiles) {
            try? FileManager.default.removeItem(at: u)
        }
    }

    /// Returns a clean PNG for Spotlight: the cached app icon directly when available
    /// (Spotlight already stamps the AdbBle mini-icon badge automatically), or a
    /// shared rounded placeholder PNG for uncached apps.
    func spotlightThumbnailURL(for hash: UInt16, expectedVersion: Int64 = 0) -> URL? {
        queue.sync {
            let key = Self.hexKey(hash)
            let rawURL = appIconsDir.appendingPathComponent("\(key).png")
            let hasValidRaw: Bool = {
                guard FileManager.default.fileExists(atPath: rawURL.path) else { return false }
                // Cached icons fetched with versionCode 0 (e.g. from Mirror picker)
                // are still valid until explicitly replaced by a newer version.
                if expectedVersion > 0, let entry = manifest[key],
                   entry.versionCode > 0, entry.versionCode != expectedVersion {
                    return false
                }
                return true
            }()
            if hasValidRaw {
                return rawURL
            }
            let placeholderURL = spotlightIconsDir.appendingPathComponent("placeholder.png")
            if !FileManager.default.fileExists(atPath: placeholderURL.path),
               let data = Self.renderSpotlightPlaceholderPNG() {
                try? data.write(to: placeholderURL, options: .atomic)
            }
            return FileManager.default.fileExists(atPath: placeholderURL.path) ? placeholderURL : nil
        }
    }

    private static func renderSpotlightPlaceholderPNG() -> Data? {
        let size = 128
        let rect = CGRect(x: 0, y: 0, width: size, height: size)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: size,
            pixelsHigh: size,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = rect.size

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = nsCtx

        let cg = nsCtx.cgContext
        cg.clear(rect)

        let iconRect = rect.insetBy(dx: 8, dy: 8)
        let bgPath = NSBezierPath(roundedRect: iconRect, xRadius: 24, yRadius: 24)
        let gradient = NSGradient(colors: [
            NSColor(calibratedRed: 0.24, green: 0.44, blue: 0.62, alpha: 1.0),
            NSColor(calibratedRed: 0.14, green: 0.24, blue: 0.36, alpha: 1.0),
        ])
        gradient?.draw(in: bgPath, angle: -90)
        NSColor(calibratedWhite: 1.0, alpha: 0.18).setStroke()
        bgPath.lineWidth = 2.0
        bgPath.stroke()

        if let appSymbol = NSImage(systemSymbolName: "apps.iphone", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 54, weight: .medium)) {
            let tinted = appSymbol.copy() as? NSImage ?? appSymbol
            tinted.lockFocus()
            NSColor(calibratedWhite: 1.0, alpha: 0.92).set()
            NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
            tinted.unlockFocus()
            let symSize = tinted.size
            let symRect = CGRect(
                x: (CGFloat(size) - symSize.width) / 2,
                y: (CGFloat(size) - symSize.height) / 2,
                width: symSize.width,
                height: symSize.height
            )
            tinted.draw(in: symRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }

        return rep.representation(using: .png, properties: [:])
    }

    /// Prunes app icons not in active top-5 that haven't been refreshed in 30 days.
    func pruneStale(activeHashes: Set<UInt16>) {
        queue.async { [weak self] in
            guard let self else { return }
            let activeKeys = Set(activeHashes.map { Self.hexKey($0) })
            let cutoff = Date().addingTimeInterval(-30 * 24 * 60 * 60)
            var changed = false
            for (key, entry) in self.manifest where !activeKeys.contains(key) && entry.fetchedAt < cutoff {
                let url = self.appIconsDir.appendingPathComponent("\(key).png")
                try? FileManager.default.removeItem(at: url)
                self.manifest.removeValue(forKey: key)
                self.nsImageCache.removeValue(forKey: key)
                self.marbleIconCache.removeValue(forKey: key)
                changed = true
            }
            if changed { self.saveManifest() }
        }
    }

    // MARK: - Transport Helpers (Wi-Fi HTTP first, L2CAP BLE fallback)

    private func fetchAsset(
        path: String,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)?,
        coalesceSuffix: String = ""
    ) async -> Data? {
        // Transport identity is part of the key: a caller with a fresh
        // endpoint must not join a fetch aimed at a stale one.
        let key = "\(endpoint?.ip ?? "-"):\(httpPort)|\(path)\(coalesceSuffix)"
        let (task, isOwner) = queue.sync { () -> (Task<Data?, Never>, Bool) in
            if let existing = inFlightFetches[key] { return (existing, false) }
            let created = Task { await self.fetchAssetUncoalesced(
                path: path, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher
            ) }
            inFlightFetches[key] = created
            return (created, true)
        }
        let data = await task.value
        if isOwner {
            queue.sync { _ = inFlightFetches.removeValue(forKey: key) }
        }
        return data
    }

    private func fetchAssetUncoalesced(
        path: String,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)?
    ) async -> Data? {
        if let endpoint, endpoint.isDiscovered, httpPort > 0,
           let url = URL(string: "http://\(endpoint.ip):\(httpPort)\(path)") {
            let key = PhoneHttp.httpKey(ip: endpoint.ip, port: httpPort)
            if !PhoneHttp.shouldSkipHttp(key) {
                var req = URLRequest(url: url)
                // Idle-timeout semantics: slow-but-progressing transfers keep resetting it.
                req.timeoutInterval = PhoneHttp.idleTimeout
                PhoneHttp.authorize(&req)
                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    PhoneHttp.recordHttpStatus(key, status: (resp as? HTTPURLResponse)?.statusCode)
                    if let http = resp as? HTTPURLResponse,
                       (200...299).contains(http.statusCode),
                       !data.isEmpty {
                        return data
                    }
                } catch {
                    // Cancellation is not a transport failure; counting it
                    // would trip the breaker for work nobody wants anymore.
                    if (error as NSError?)?.code != NSURLErrorCancelled {
                        PhoneHttp.recordHttp(key, reachable: false)
                    }
                }
            }
        }
        if let l2capFetcher, let data = await l2capFetcher(path), !data.isEmpty {
            return data
        }
        return nil
    }

    /// Parses `ICNB` binary sprite bundle from `/app/icons?pkgs=...`.
    private func parseAndStoreSpriteBundle(
        _ data: Data,
        metadata: [(pkg: String, hash: UInt16, label: String, versionCode: Int64)]
    ) -> Int {
        let bytes = [UInt8](data)
        guard bytes.count >= 6,
              bytes[0] == 0x49, bytes[1] == 0x43, bytes[2] == 0x4E, bytes[3] == 0x42
        else { return 0 }

        let count = Int(bytes[4]) << 8 | Int(bytes[5])
        var pos = 6
        var stored = 0
        var storedPkgs: [String] = []
        let labelByPkg = Dictionary(uniqueKeysWithValues: metadata.map { ($0.pkg, $0.label) })

        queue.sync {
            for _ in 0..<count {
                guard pos < bytes.count else { break }
                let pkgLen = Int(bytes[pos])
                pos += 1
                guard pos + pkgLen + 8 <= bytes.count else { break }
                let pkg = String(bytes: bytes[pos..<(pos + pkgLen)], encoding: .utf8) ?? ""
                pos += pkgLen
                let ver = Int64(UInt32(bytes[pos]) << 24 | UInt32(bytes[pos + 1]) << 16 | UInt32(bytes[pos + 2]) << 8 | UInt32(bytes[pos + 3]))
                pos += 4
                let pngLen = Int(UInt32(bytes[pos]) << 24 | UInt32(bytes[pos + 1]) << 16 | UInt32(bytes[pos + 2]) << 8 | UInt32(bytes[pos + 3]))
                pos += 4
                guard pngLen > 0, pos + pngLen <= bytes.count else { break }
                let pngData = Data(bytes[pos..<(pos + pngLen)])
                pos += pngLen

                let hash = CborCodec.appHash16(pkg)
                let key = Self.hexKey(hash)
                let fileURL = appIconsDir.appendingPathComponent("\(key).png")
                try? pngData.write(to: fileURL, options: .atomic)
                manifest[key] = ManifestEntry(
                    pkg: pkg,
                    label: labelByPkg[pkg] ?? pkg,
                    versionCode: ver,
                    fetchedAt: Date()
                )
                nsImageCache.removeValue(forKey: key)
                marbleIconCache.removeValue(forKey: key)
                stored += 1
                storedPkgs.append(pkg)
            }
            if stored > 0 { saveManifest() }
        }
        if !storedPkgs.isEmpty, let onAppIconStored {
            DispatchQueue.main.async {
                for pkg in storedPkgs { onAppIconStored(pkg) }
            }
        }
        return stored
    }
}
