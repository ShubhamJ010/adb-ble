import AppKit
import Foundation

extension IconCache {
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
    func fetchAndStore(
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

    static func pruneDirectory(_ dir: URL, maxFiles: Int) {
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

    static func renderSpotlightPlaceholderPNG() -> Data? {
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

    func fetchAsset(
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

}
