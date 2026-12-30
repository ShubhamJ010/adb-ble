import AppKit
import Foundation

extension AppModel {
    func fetchPhoneData(
        path: String,
        httpPort: Int? = nil,
        preferredPsm: Int = 0,
        maxBytes: Int = 4 * 1024 * 1024
    ) async -> Data? {
        await fetchPhonePayload(
            path: path,
            httpPort: httpPort,
            preferredPsm: preferredPsm,
            maxBytes: maxBytes
        )?.data
    }

    func fetchPhonePayload(
        path: String,
        httpPort: Int? = nil,
        preferredPsm: Int = 0,
        maxBytes: Int
    ) async -> (data: Data, via: String)? {
        let port = httpPort ?? phoneHttpPort
        if let endpoint, endpoint.isDiscovered, port > 0,
           !PhoneHttp.shouldSkipHttp(PhoneHttp.httpKey(ip: endpoint.ip, port: port)),
           let url = URL(string: "http://\(endpoint.ip):\(port)\(path)"),
           let data = await httpImage(url, key: PhoneHttp.httpKey(ip: endpoint.ip, port: port), method: "GET"),
           !data.isEmpty, data.count <= maxBytes {
            return (data, "Wi-Fi")
        }

        let psm: UInt16?
        if preferredPsm > 0, preferredPsm <= Int(UInt16.max) {
            psm = UInt16(preferredPsm)
        } else {
            psm = await ble.ensureL2capPsm()
        }
        if let psm,
           let data = await ble.fetchViaL2cap(psm: psm, path: path, maxBytes: maxBytes),
           !data.isEmpty {
            return (data, "BLE L2CAP")
        }
        return nil
    }

    func fetchImage(sha: String, port: Int, psm: Int) async -> (data: Data, via: String)? {
        guard ClipImagePath.isValidSHA(sha) else { return nil }
        return await fetchPhonePayload(
            path: ClipImagePath.path(sha: sha),
            httpPort: port,
            preferredPsm: psm,
            maxBytes: Self.maxImageBytes
        )
    }

    // MARK: - Phone -> Mac

    func handlePhoneImageAvailable(
        port: Int,
        size: Int,
        sha256: String,
        psm: Int = 0,
        seq: Int64 = 0,
        lastCopiedAtMs: Int64 = 0
    ) {
        // Scrcpy's native clipboard is text-only (ADR-0014), so BLE/HTTP image
        // and screenshot sync stays active while mirroring.
        guard isSyncClipboardImagesEnabled else { return }
        guard size > 0, size <= Self.maxImageBytes else {
            appendLog("skipped oversized image (\(size / 1024) KB)")
            return
        }
        guard ClipImagePath.isValidSHA(sha256) else {
            appendLog("skipped malformed image hash")
            return
        }
        if port > 0 { phoneHttpPort = port }

        let deviceID = activeClipDeviceID
        var record: MacClipRecord?
        if seq > 0 {
            let result = clipStore.upsertRemoteQuickImage(
                deviceID: deviceID,
                seq: seq,
                lastCopiedAtMs: lastCopiedAtMs > 0 ? lastCopiedAtMs : clipStore.nowProvider(),
                sha: sha256,
                byteSize: size
            )
            guard result.changed, let upserted = result.record else { return }
            record = upserted
            let gap = clipStore.recordQuickSeq(deviceID: deviceID, seq: seq)
            if gap { refreshClipHistory() }
        }

        // Same image already cached: read off the main thread and install once
        // without touching the network or tripping the upload echo hash.
        let cachedCandidate: URL? = {
            if let cachedPath = record?.localImagePath, !cachedPath.isEmpty {
                return URL(fileURLWithPath: cachedPath)
            }
            return clipStore.existingImageURL(sha: sha256)
        }()
        if let cachedCandidate {
            let recordID = record?.id
            let hadPath = record?.localImagePath != nil
            let store = clipStore
            Task { @MainActor [weak self] in
                let loaded = await Task.detached(priority: .userInitiated) { () -> (Data, ImageFormat)? in
                    guard FileManager.default.fileExists(atPath: cachedCandidate.path),
                          let data = try? Data(contentsOf: cachedCandidate) else { return nil }
                    return (data, ImageFormat.detect(data))
                }.value
                guard let self else { return }
                if let (data, format) = loaded {
                    if let recordID, !hadPath {
                        store.updateLocalImagePath(recordID, path: cachedCandidate.path)
                    }
                    self.installImage(
                        data: data,
                        fileURL: cachedCandidate,
                        format: format,
                        wireSha256: sha256,
                        recordID: recordID,
                        via: "cache"
                    )
                    return
                }
                self.downloadPhoneImage(sha256: sha256, port: port, psm: psm, recordID: recordID)
            }
            return
        }

        if record != nil { publishClipboardState() }
        downloadPhoneImage(sha256: sha256, port: port, psm: psm, recordID: record?.id)
    }

    func downloadPhoneImage(sha256: String, port: Int, psm: Int, recordID: Int64?) {
        guard sha256 != clipboard.inFlightImageSha256 else { return }
        clipboard.inFlightImageTask?.cancel()
        clipboard.inFlightImageSha256 = sha256

        let preferredPsm = psm > 0 ? psm : ble.phoneL2capPsm
        clipboard.inFlightImageTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let fetched = await self.fetchImage(sha: sha256, port: port, psm: preferredPsm)
            guard !Task.isCancelled, self.clipboard.inFlightImageSha256 == sha256 else { return }
            guard let fetched else {
                self.finishDownload(sha256, log: "image download failed")
                return
            }
            let format = ImageFormat.detect(fetched.data)
            guard let fileURL = self.clipStore.cacheImage(
                fetched.data,
                sha: sha256,
                mimeType: format.mimeType
            ) else {
                self.finishDownload(sha256, log: "image download failed: could not write file")
                return
            }
            if let recordID {
                self.clipStore.updateLocalImagePath(recordID, path: fileURL.path)
            }
            let store = self.clipStore
            Task.detached(priority: .utility) { store.prune() }
            self.clipboard.inFlightImageSha256 = nil
            self.installImage(
                data: fetched.data,
                fileURL: fileURL,
                format: format,
                wireSha256: sha256,
                recordID: recordID,
                via: fetched.via
            )
        }
    }

    func finishDownload(_ sha256: String, log: String) {
        guard clipboard.inFlightImageSha256 == sha256 else { return }
        clipboard.inFlightImageSha256 = nil
        appendLog(log)
    }

    func installImage(
        data: Data,
        fileURL: URL,
        format: ImageFormat,
        wireSha256: String,
        recordID: Int64?,
        via: String
    ) {
        let receivedAt = Date()
        clipboard.phoneClipboardImageURL = fileURL
        publishClipboardState()

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: format.pasteboardType)
        ble.markLocalPasteboardChange()

        device.lastSync = receivedAt
        appendLog("copied image from phone (\(data.count / 1024) KB) via \(via) ✅")
        MacNotificationHub.shared.notifyImage(
            tempFileURL: fileURL,
            source: device.deviceName ?? "Phone",
            sizeBytes: data.count
        )
        loadImageDetails(fileURL, wireSha256: wireSha256, recordID: recordID)
    }

    /// Thumbnail and pixel size for the feed card, off the main thread.
    /// Persists a compact JPEG thumbnail in `ClipThumbs` so future launches
    /// and cache evictions never need to ask the phone for it again.
    func loadImageDetails(_ fileURL: URL, wireSha256: String, recordID: Int64?) {
        let store = clipStore
        let needsDims = recordID.flatMap { store.recordByID($0) }.map { $0.width <= 0 || $0.height <= 0 } ?? true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if let thumbURL = store.existingThumbnailURL(sha: wireSha256),
               let data = try? Data(contentsOf: thumbURL),
               let cachedThumb = NSImage(data: data) {
                let dims = needsDims ? Self.imageDimensions(from: fileURL) : nil
                DispatchQueue.main.async {
                    self?.applyThumbnail(cachedThumb, dimensions: dims, sha: wireSha256, recordID: needsDims ? recordID : nil)
                }
                return
            }
            let details = Self.makeThumbnail(from: fileURL, maxPixelSize: 160)
            if let jpeg = details.jpeg {
                store.cacheThumbnail(jpeg, sha: wireSha256)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.applyThumbnail(
                    details.image,
                    dimensions: details.dimensions,
                    sha: wireSha256,
                    recordID: needsDims ? recordID : nil
                )
            }
        }
    }

    /// Loads a thumbnail for a feed image from the Mac's thumbnail cache,
    /// downsamples from a local full-res file if present, or fetches the
    /// low-def `?thumb=1` JPEG from the phone once and caches it on Mac.
    func ensureThumbnail(for image: ClipFeedImage) {
        let sha = image.id
        guard image.thumbnail == nil,
              clipboard.clipThumbFetchTasks[sha] == nil,
              ClipImagePath.isValidSHA(sha)
        else { return }
        if let current = clipboard.clipFeedImages.first(where: { $0.id == sha }), current.thumbnail != nil {
            return
        }

        let store = clipStore
        let fileURL = image.fileURL
        let rec = record(for: image)
        let recordID = rec?.id
        let isRemote = rec.map { $0.sourceDeviceID != ClipConstants.localDeviceID } ?? false

        clipboard.clipThumbFetchTasks[sha] = Task { @MainActor [weak self] in
            defer { self?.clipboard.clipThumbFetchTasks[sha] = nil }
            let local = await Task.detached(priority: .userInitiated) { () -> (NSImage?, CGSize?) in
                if let thumbURL = store.existingThumbnailURL(sha: sha),
                   let data = try? Data(contentsOf: thumbURL),
                   let img = NSImage(data: data) {
                    return (img, nil)
                }
                let candidate: URL? = FileManager.default.fileExists(atPath: fileURL.path)
                    ? fileURL
                    : store.existingImageURL(sha: sha)
                if let candidate {
                    let details = Self.makeThumbnail(from: candidate, maxPixelSize: 160)
                    if let jpeg = details.jpeg {
                        store.cacheThumbnail(jpeg, sha: sha)
                    }
                    return (details.image, details.dimensions)
                }
                return (nil, nil)
            }.value

            guard let self else { return }
            if let thumb = local.0 {
                self.clipboard.clipThumbFailedShas.remove(sha)
                self.applyThumbnail(thumb, dimensions: local.1, sha: sha, recordID: recordID)
                return
            }

            guard isRemote, !self.clipboard.clipThumbFailedShas.contains(sha) else { return }
            self.enqueueRemoteThumbnailFetch(sha: sha, recordID: recordID)
        }
    }

    func enqueueRemoteThumbnailFetch(sha: String, recordID: Int64?) {
        if !clipboard.clipThumbPendingShas.contains(where: { $0.sha == sha }) {
            clipboard.clipThumbPendingShas.append((sha: sha, recordID: recordID))
        }
        drainRemoteThumbnailQueue()
    }

    /// Caps remote `?thumb=1` requests at 2 to match Android's MiniHttpServer pool.
    func drainRemoteThumbnailQueue() {
        while clipboard.clipThumbNetworkInFlight < 2, !clipboard.clipThumbPendingShas.isEmpty {
            let next = clipboard.clipThumbPendingShas.removeFirst()
            clipboard.clipThumbNetworkInFlight += 1
            let store = clipStore
            Task { @MainActor [weak self] in
                defer {
                    self?.clipboard.clipThumbNetworkInFlight -= 1
                    self?.drainRemoteThumbnailQueue()
                }
                guard let self, self.clipboard.clipFeedImages.contains(where: { $0.id == next.sha }) else { return }
                guard let data = await self.fetchPhoneData(
                    path: ClipImagePath.thumbPath(sha: next.sha),
                    maxBytes: 256 * 1024
                ), let thumb = NSImage(data: data) else {
                    self.clipboard.clipThumbFailedShas.insert(next.sha)
                    return
                }
                guard self.clipboard.clipFeedImages.contains(where: { $0.id == next.sha }) else { return }
                store.cacheThumbnail(data, sha: next.sha)
                self.applyThumbnail(thumb, dimensions: nil, sha: next.sha, recordID: next.recordID)
            }
        }
    }

}
