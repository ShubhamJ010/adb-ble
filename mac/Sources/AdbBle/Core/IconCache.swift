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
    private let contactPhotosDir: URL
    private let notifImagesDir: URL
    private let albumArtDir: URL
    private let manifestURL: URL
    private let queue = DispatchQueue(label: "in.sj010.adbble.iconcache", qos: .utility)
    private var manifest: [String: ManifestEntry] = [:]
    private var inFlightKeys: Set<String> = []
    private var nsImageCache: [String: NSImage] = [:]
    /// Decoded contact photos / notification images, so SwiftUI row bodies do not
    /// re-read PNGs from disk on every render pass.
    private let imageMemoryCache = NSCache<NSString, NSImage>()
    private var lastAlbumArt: (hash: String, image: NSImage)?

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let root = caches.appendingPathComponent("in.sj010.adbble.mac", isDirectory: true)
        appIconsDir = root.appendingPathComponent("AppIcons", isDirectory: true)
        contactPhotosDir = root.appendingPathComponent("ContactPhotos", isDirectory: true)
        notifImagesDir = root.appendingPathComponent("NotifImages", isDirectory: true)
        albumArtDir = root.appendingPathComponent("AlbumArt", isDirectory: true)
        manifestURL = appIconsDir.appendingPathComponent("manifest.json")

        try? FileManager.default.createDirectory(at: appIconsDir, withIntermediateDirectories: true)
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
            if let cached = lastAlbumArt, cached.hash == hash {
                return cached.image
            }
            let url = albumArtDir.appendingPathComponent("\(hash).jpg")
            guard let img = NSImage(contentsOf: url) else { return nil }
            lastAlbumArt = (hash, img)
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
        let shouldStart = queue.sync { () -> Bool in
            if inFlightKeys.contains("icon:\(key)") { return false }
            inFlightKeys.insert("icon:\(key)")
            return true
        }
        guard shouldStart else { return nil }
        defer {
            queue.sync { _ = inFlightKeys.remove("icon:\(key)") }
        }

        let encoded = pkg.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pkg
        let path = "/app/icon?pkg=\(encoded)"
        guard let png = await fetchAsset(path: path, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher),
              png.count > 16
        else { return nil }

        return queue.sync {
            let fileURL = appIconsDir.appendingPathComponent("\(key).png")
            try? png.write(to: fileURL, options: .atomic)
            manifest[key] = ManifestEntry(pkg: pkg, label: label, versionCode: versionCode, fetchedAt: Date())
            nsImageCache.removeValue(forKey: key)
            saveManifest()
            return fileURL
        }
    }

    func ensureContactPhoto(
        hash: String,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)? = nil
    ) async -> URL? {
        if let existing = cachedContactPhotoURL(for: hash) { return existing }
        let encoded = hash.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? hash
        let path = "/app/contact-photo?hash=\(encoded)"
        guard let png = await fetchAsset(path: path, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher),
              png.count > 16
        else { return nil }
        return queue.sync {
            let url = contactPhotosDir.appendingPathComponent("\(hash).png")
            try? png.write(to: url, options: .atomic)
            return url
        }
    }

    func ensureNotifImage(
        key: String,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)? = nil
    ) async -> URL? {
        if let existing = cachedNotifImageURL(for: key) { return existing }
        let encoded = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key
        let path = "/app/notif-image?key=\(encoded)"
        guard let png = await fetchAsset(path: path, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher),
              png.count > 16
        else { return nil }
        return queue.sync {
            let url = notifImagesDir.appendingPathComponent("\(key).png")
            try? png.write(to: url, options: .atomic)
            return url
        }
    }

    func ensureAlbumArt(
        hash: String,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)? = nil
    ) async -> URL? {
        if let existing = cachedAlbumArtURL(for: hash) { return existing }
        let key = "art:\(hash)"
        let shouldStart = queue.sync { () -> Bool in
            if inFlightKeys.contains(key) { return false }
            inFlightKeys.insert(key)
            return true
        }
        guard shouldStart else { return nil }
        defer {
            queue.sync { _ = inFlightKeys.remove(key) }
        }

        let encoded = hash.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? hash
        let path = "/app/album-art?hash=\(encoded)"
        guard let imgData = await fetchAsset(path: path, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher),
              imgData.count > 16
        else { return nil }
        return queue.sync {
            let url = albumArtDir.appendingPathComponent("\(hash).jpg")
            try? imgData.write(to: url, options: .atomic)
            if let img = NSImage(data: imgData) {
                lastAlbumArt = (hash, img)
            }
            Self.pruneDirectory(albumArtDir, maxFiles: 30)
            return url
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
        l2capFetcher: ((String) async -> Data?)?
    ) async -> Data? {
        if let endpoint, endpoint.isDiscovered, httpPort > 0,
           let url = URL(string: "http://\(endpoint.ip):\(httpPort)\(path)") {
            var req = URLRequest(url: url)
            req.timeoutInterval = 4
            PhoneHttp.authorize(&req)
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               !data.isEmpty {
                return data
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
                stored += 1
            }
            if stored > 0 { saveManifest() }
        }
        return stored
    }
}
