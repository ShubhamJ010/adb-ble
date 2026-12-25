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

/// Transport a clipboard image can move over: LAN HTTP while the phone is on
/// Wi-Fi, BLE L2CAP when it is not. Download and upload both walk one ordered
/// list of these, so neither path carries its own fallback chain.
enum ClipImageRoute: Equatable {
    case http(ip: String, port: Int)
    case l2cap(psm: UInt16)

    var label: String {
        switch self {
        case .http: "Wi-Fi"
        case .l2cap: "BLE L2CAP"
        }
    }
}

extension AppModel {
    // MARK: - Shared phone HTTP / L2CAP fetch

    /// Fetches one bounded payload from the phone: LAN HTTP first when the
    /// endpoint is known and the breaker is closed, then BLE L2CAP.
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

    private func fetchPhonePayload(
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

    private func fetchImage(sha: String, port: Int, psm: Int) async -> (data: Data, via: String)? {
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

    private func downloadPhoneImage(sha256: String, port: Int, psm: Int, recordID: Int64?) {
        guard sha256 != inFlightImageSha256 else { return }
        inFlightImageTask?.cancel()
        inFlightImageSha256 = sha256

        let preferredPsm = psm > 0 ? psm : ble.phoneL2capPsm
        inFlightImageTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let fetched = await self.fetchImage(sha: sha256, port: port, psm: preferredPsm)
            guard !Task.isCancelled, self.inFlightImageSha256 == sha256 else { return }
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
            self.inFlightImageSha256 = nil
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

    private func finishDownload(_ sha256: String, log: String) {
        guard inFlightImageSha256 == sha256 else { return }
        inFlightImageSha256 = nil
        appendLog(log)
    }

    private func installImage(
        data: Data,
        fileURL: URL,
        format: ImageFormat,
        wireSha256: String,
        recordID: Int64?,
        via: String
    ) {
        let receivedAt = Date()
        phoneClipboardImageURL = fileURL
        publishClipboardState()

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: format.pasteboardType)
        ble.markLocalPasteboardChange()

        lastSync = receivedAt
        appendLog("copied image from phone (\(data.count / 1024) KB) via \(via) ✅")
        MacNotificationHub.shared.notifyImage(
            tempFileURL: fileURL,
            source: deviceName ?? "Phone",
            sizeBytes: data.count
        )
        loadImageDetails(fileURL, wireSha256: wireSha256, recordID: recordID)
    }

    /// Thumbnail and pixel size for the feed card, off the main thread.
    /// Persists a compact JPEG thumbnail in `ClipThumbs` so future launches
    /// and cache evictions never need to ask the phone for it again.
    private func loadImageDetails(_ fileURL: URL, wireSha256: String, recordID: Int64?) {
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
              clipThumbFetchTasks[sha] == nil,
              ClipImagePath.isValidSHA(sha)
        else { return }
        if let current = clipFeedImages.first(where: { $0.id == sha }), current.thumbnail != nil {
            return
        }

        let store = clipStore
        let fileURL = image.fileURL
        let rec = record(for: image)
        let recordID = rec?.id
        let isRemote = rec.map { $0.sourceDeviceID != ClipConstants.localDeviceID } ?? false

        clipThumbFetchTasks[sha] = Task { @MainActor [weak self] in
            defer { self?.clipThumbFetchTasks[sha] = nil }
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
                self.clipThumbFailedShas.remove(sha)
                self.applyThumbnail(thumb, dimensions: local.1, sha: sha, recordID: recordID)
                return
            }

            guard isRemote, !self.clipThumbFailedShas.contains(sha) else { return }
            self.enqueueRemoteThumbnailFetch(sha: sha, recordID: recordID)
        }
    }

    private func enqueueRemoteThumbnailFetch(sha: String, recordID: Int64?) {
        if !clipThumbPendingShas.contains(where: { $0.sha == sha }) {
            clipThumbPendingShas.append((sha: sha, recordID: recordID))
        }
        drainRemoteThumbnailQueue()
    }

    /// Caps remote `?thumb=1` requests at 2 to match Android's MiniHttpServer pool.
    private func drainRemoteThumbnailQueue() {
        while clipThumbNetworkInFlight < 2, !clipThumbPendingShas.isEmpty {
            let next = clipThumbPendingShas.removeFirst()
            clipThumbNetworkInFlight += 1
            let store = clipStore
            Task { @MainActor [weak self] in
                defer {
                    self?.clipThumbNetworkInFlight -= 1
                    self?.drainRemoteThumbnailQueue()
                }
                guard let self, self.clipFeedImages.contains(where: { $0.id == next.sha }) else { return }
                guard let data = await self.fetchPhoneData(
                    path: ClipImagePath.thumbPath(sha: next.sha),
                    maxBytes: 256 * 1024
                ), let thumb = NSImage(data: data) else {
                    self.clipThumbFailedShas.insert(next.sha)
                    return
                }
                guard self.clipFeedImages.contains(where: { $0.id == next.sha }) else { return }
                store.cacheThumbnail(data, sha: next.sha)
                self.applyThumbnail(thumb, dimensions: nil, sha: next.sha, recordID: next.recordID)
            }
        }
    }

    private func applyThumbnail(_ thumbnail: NSImage?, dimensions: CGSize?, sha: String, recordID: Int64?) {
        if let recordID, let dimensions {
            clipStore.updateImageDimensions(
                recordID,
                width: Int(dimensions.width),
                height: Int(dimensions.height)
            )
        }
        guard let index = clipFeedImages.firstIndex(where: { $0.id == sha }) else { return }
        if let thumbnail {
            clipFeedImages[index].thumbnail = thumbnail
        }
        if let dimensions {
            clipFeedImages[index].dimensions = dimensions
            clipFeedImages[index].width = Int(dimensions.width)
            clipFeedImages[index].height = Int(dimensions.height)
        }
    }

    private static func imageDimensions(from fileURL: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = props[kCGImagePropertyPixelHeight] as? CGFloat else {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    private static func makeThumbnail(from fileURL: URL, maxPixelSize: Int) -> (image: NSImage?, jpeg: Data?, dimensions: CGSize?) {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
            return (nil, nil, nil)
        }
        var dimensions: CGSize?
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
           let height = props[kCGImagePropertyPixelHeight] as? CGFloat {
            dimensions = CGSize(width: width, height: height)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return (nil, nil, dimensions)
        }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        let rep = NSBitmapImageRep(cgImage: cg)
        let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.72])
        return (image, jpeg, dimensions ?? CGSize(width: cg.width, height: cg.height))
    }

    // MARK: - Mac -> Phone

    func prepareAndPushMacImage(_ rawData: Data, mimeType: String, ignoreShaMatch: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let png = mimeType == "image/tiff" ? Self.convertToPNG(rawData) : nil
            let data = png ?? rawData
            let format = png == nil ? ImageFormat(mimeType: mimeType) : .png
            guard !data.isEmpty, data.count <= Self.maxImageBytes else {
                DispatchQueue.main.async {
                    self?.appendLog("skipped oversized image (\(data.count / 1024) KB)")
                }
                return
            }
            let sha256 = Self.sha256Hex(data)
            DispatchQueue.main.async {
                guard let self else { return }
                if !ignoreShaMatch, sha256 == self.lastSyncedImageSha256 { return }
                self.lastSyncedImageSha256 = sha256
                let app = NSWorkspace.shared.frontmostApplication?.localizedName
                if self.clipStore.recordLocalImage(
                    data: data,
                    sha: sha256,
                    mimeType: format.mimeType,
                    sourceApp: app
                ) != nil {
                    self.publishClipboardState()
                }
                self.appendLog("pushing image to phone (\(data.count / 1024) KB)…")
                self.pushImageToPhone(data, format: format, sha256: sha256)
            }
        }
    }

    func handleMacImageDetected(_ rawData: Data, mimeType: String) {
        guard isSyncClipboardImagesEnabled else { return }
        pushMacClipImage(rawData, mimeType: mimeType, ignoreShaMatch: false)
    }

    private func pushImageToPhone(_ data: Data, format: ImageFormat, sha256: String, isRetry: Bool = false) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            for route in await self.uploadRoutes() {
                guard await self.sendImage(route, data: data, format: format) else { continue }
                self.lastSyncedImageSha256 = sha256
                self.lastSync = Date()
                self.appendLog("pushed image to phone (\(data.count / 1024) KB) via \(route.label) ✅")
                return
            }
            self.appendLog("failed uploading image")
            if isRetry {
                self.errorText = "Image upload failed"
            } else {
                self.retryAfterReconnect { [weak self] in
                    self?.pushImageToPhone(data, format: format, sha256: sha256, isRetry: true)
                }
            }
        }
    }

    /// Cached port/psm first; a fresh `0x02` round trip only when both are cold.
    private func uploadRoutes() async -> [ClipImageRoute] {
        if let routes = cachedUploadRoutes() { return routes }
        guard let info = await requestImagePort() else { return [] }
        if info.port > 0 { phoneHttpPort = info.port }
        return cachedUploadRoutes() ?? []
    }

    private func cachedUploadRoutes() -> [ClipImageRoute]? {
        var routes: [ClipImageRoute] = []
        if let endpoint, endpoint.isDiscovered, phoneHttpPort > 0,
           !PhoneHttp.shouldSkipHttp(PhoneHttp.httpKey(ip: endpoint.ip, port: phoneHttpPort)) {
            routes.append(.http(ip: endpoint.ip, port: phoneHttpPort))
        }
        if ble.phoneL2capPsm > 0 { routes.append(.l2cap(psm: UInt16(ble.phoneL2capPsm))) }
        return routes.isEmpty ? nil : routes
    }

    func requestImagePort() async -> (port: Int, psm: Int)? {
        await withCheckedContinuation { continuation in
            ble.requestImagePushPort { result in
                continuation.resume(returning: try? result.get())
            }
        }
    }

    private func sendImage(_ route: ClipImageRoute, data: Data, format: ImageFormat) async -> Bool {
        switch route {
        case .http(let ip, let port):
            guard let url = URL(string: "http://\(ip):\(port)/clip/image") else { return false }
            return await httpImage(
                url,
                key: PhoneHttp.httpKey(ip: ip, port: port),
                method: "POST",
                body: data,
                mimeType: format.mimeType
            ) != nil
        case .l2cap(let psm):
            return await ble.uploadViaL2cap(
                psm: psm,
                path: "/clip/image",
                mimeType: format.mimeType,
                body: data
            ) != nil
        }
    }

    /// One HTTP exchange for either direction; feeds the same circuit breaker.
    /// Nil covers transport errors, non-2xx and empty bodies, so both directions
    /// fail the same way and move on to the next route.
    private func httpImage(
        _ url: URL,
        key: String,
        method: String,
        body: Data? = nil,
        mimeType: String? = nil
    ) async -> Data? {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = PhoneHttp.idleTimeout
        if let mimeType { request.setValue(mimeType, forHTTPHeaderField: "Content-Type") }
        PhoneHttp.authorize(&request)
        do {
            let (data, response) = if let body {
                try await URLSession.shared.upload(for: request, from: body)
            } else {
                try await URLSession.shared.data(for: request)
            }
            let status = (response as? HTTPURLResponse)?.statusCode
            PhoneHttp.recordHttpStatus(key, status: status)
            guard let status, (200...299).contains(status), !data.isEmpty else { return nil }
            return data
        } catch {
            PhoneHttp.recordHttpStatus(key, status: nil)
            return nil
        }
    }

    // MARK: - Lazy image cache access

    private func record(for image: ClipFeedImage) -> MacClipRecord? {
        if let id = image.recordID, let record = clipStore.recordByID(id) {
            return record
        }
        return clipRecords.first { $0.isImage && $0.sha256 == image.id }
    }

    /// Returns the local content-addressed file for an image, lazily fetching
    /// remote phone images whose cache file is missing.
    func ensureImageFile(for image: ClipFeedImage) async -> URL? {
        if FileManager.default.fileExists(atPath: image.fileURL.path) {
            return image.fileURL
        }
        if let cached = clipStore.existingImageURL(sha: image.id) {
            if let record = record(for: image) {
                clipStore.updateLocalImagePath(record.id, path: cached.path)
                publishClipboardState()
            }
            return cached
        }
        guard let record = record(for: image),
              record.sourceDeviceID != ClipConstants.localDeviceID,
              ClipImagePath.isValidSHA(image.id)
        else { return nil }

        if let inFlight = clipImageFetchTasks[image.id] {
            await inFlight.value
            return clipStore.existingImageURL(sha: image.id)
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.downloadRemoteImageForCache(sha: image.id, recordID: record.id)
        }
        clipImageFetchTasks[image.id] = task
        await task.value
        clipImageFetchTasks[image.id] = nil
        return clipStore.existingImageURL(sha: image.id)
    }

    private func downloadRemoteImageForCache(sha: String, recordID: Int64) async {
        guard let fetched = await fetchImage(sha: sha, port: phoneHttpPort, psm: ble.phoneL2capPsm) else {
            appendLog("image download failed")
            return
        }
        let format = ImageFormat.detect(fetched.data)
        guard let fileURL = clipStore.cacheImage(fetched.data, sha: sha, mimeType: format.mimeType) else {
            appendLog("image download failed: could not write file")
            return
        }
        clipStore.updateLocalImagePath(recordID, path: fileURL.path)
        clipStore.prune()
        publishClipboardState()
        loadImageDetails(fileURL, wireSha256: sha, recordID: recordID)
    }

    func copyImageToPasteboard(_ image: ClipFeedImage) {
        if let data = try? Data(contentsOf: image.fileURL) {
            copyImageData(data)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let url = await self.ensureImageFile(for: image),
                  let data = try? Data(contentsOf: url)
            else {
                self.errorText = "Image unavailable"
                return
            }
            self.copyImageData(data)
        }
    }

    private func copyImageData(_ data: Data) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: ImageFormat.detect(data).pasteboardType)
        ble.markLocalPasteboardChange()
        NSSound(named: "Tink")?.play()
    }

    func saveImageToDownloads() {
        guard let url = phoneClipboardImageURL else {
            errorText = "No image to save"
            return
        }
        if FileManager.default.fileExists(atPath: url.path) {
            saveImage(at: url)
        } else {
            errorText = "No image to save"
        }
    }

    func saveImageToDownloads(_ image: ClipFeedImage) {
        if FileManager.default.fileExists(atPath: image.fileURL.path) {
            saveImage(at: image.fileURL)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let url = await self.ensureImageFile(for: image) else {
                self.errorText = "No image to save"
                return
            }
            self.saveImage(at: url)
        }
    }

    private func saveImage(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorText = "No image to save"
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension
        let filename = "SyncedImage_\(formatter.string(from: Date())).\(ext)"
        guard let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        do {
            try FileManager.default.copyItem(at: url, to: downloads.appendingPathComponent(filename))
            appendLog("saved image to Downloads: \(filename) ⬇️")
            NSSound(named: "Glass")?.play()
        } catch {
            appendLog("failed saving image to Downloads: \(error.localizedDescription)")
        }
    }

    func openImageInPreview() {
        guard let url = phoneClipboardImageURL else { return }
        openImage(at: url)
    }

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

    private func openImage(at url: URL) {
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
    private static func toggleQuickLook(_ url: URL) {
        if QuickLookPreview.currentURL?.standardizedFileURL == url.standardizedFileURL {
            QuickLookPreview.close()
        } else {
            QuickLookPreview.present(url)
        }
    }

    private static func quickLookFileName(_ raw: String, fallback: String) -> String {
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
