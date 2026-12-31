import AppKit
import Foundation

extension ClipboardStore {
    func applyThumbnail(_ thumbnail: NSImage?, dimensions: CGSize?, sha: String, recordID: Int64?) {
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

    static func imageDimensions(from fileURL: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = props[kCGImagePropertyPixelHeight] as? CGFloat else {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    static func makeThumbnail(from fileURL: URL, maxPixelSize: Int) -> (image: NSImage?, jpeg: Data?, dimensions: CGSize?) {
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
            let png = mimeType == "image/tiff" ? ClipboardStore.convertToPNG(rawData) : nil
            let data = png ?? rawData
            let format = png == nil ? ImageFormat(mimeType: mimeType) : .png
            guard !data.isEmpty, data.count <= AppModel.maxImageBytes else {
                DispatchQueue.main.async {
                    self?.appendLog("skipped oversized image (\(data.count / 1024) KB)")
                }
                return
            }
            let sha256 = ClipboardStore.sha256Hex(data)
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

    func pushImageNow(_ rawData: Data, mimeType: String) async -> Bool {
        let png = mimeType == "image/tiff" ? ClipboardStore.convertToPNG(rawData) : nil
        let data = png ?? rawData
        let format = png == nil ? ImageFormat(mimeType: mimeType) : .png
        guard !data.isEmpty, data.count <= AppModel.maxImageBytes else {
            appendLog("skipped oversized image (\(data.count / 1024) KB)")
            return false
        }
        let sha256 = ClipboardStore.sha256Hex(data)
        appendLog("pushing mirror image to phone (\(data.count / 1024) KB)…")
        for route in await uploadRoutes() {
            guard await sendImage(route, data: data, format: format) else { continue }
            lastSyncedImageSha256 = sha256
            device.lastSync = Date()
            appendLog("pushed mirror image to phone (\(data.count / 1024) KB) via \(route.label) ✅")
            return true
        }
        appendLog("failed uploading mirror image")
        return false
    }

    func pushImageToPhone(_ data: Data, format: ImageFormat, sha256: String, isRetry: Bool = false) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            for route in await self.uploadRoutes() {
                guard await self.sendImage(route, data: data, format: format) else { continue }
                self.lastSyncedImageSha256 = sha256
                self.device.lastSync = Date()
                self.appendLog("pushed image to phone (\(data.count / 1024) KB) via \(route.label) ✅")
                return
            }
            self.appendLog("failed uploading image")
            if isRetry {
                self.device.errorText = "Image upload failed"
            } else {
                self.link.retryAfterReconnect { [weak self] in
                    self?.pushImageToPhone(data, format: format, sha256: sha256, isRetry: true)
                }
            }
        }
    }

    /// Cached port/psm first; a fresh `0x02` round trip only when both are cold.

    func uploadRoutes() async -> [ClipImageRoute] {
        if let routes = cachedUploadRoutes() { return routes }
        guard let info = await requestImagePort() else { return [] }
        if info.port > 0 { phoneHttpPort = info.port }
        return cachedUploadRoutes() ?? []
    }

    func cachedUploadRoutes() -> [ClipImageRoute]? {
        var routes: [ClipImageRoute] = []
        if let endpoint, endpoint.isDiscovered, phoneHttpPort > 0,
           !PhoneHttp.shouldSkipHttp(PhoneHttp.httpKey(ip: endpoint.ip, port: phoneHttpPort)) {
            routes.append(.http(ip: endpoint.ip, port: phoneHttpPort))
        }
        if ble.phoneL2capPsm > 0 { routes.append(.l2cap(psm: UInt16(ble.phoneL2capPsm))) }
        return routes.isEmpty ? nil : routes
    }

    func sendImage(_ route: ClipImageRoute, data: Data, format: ImageFormat) async -> Bool {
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

    func httpImage(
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

    func record(for image: ClipFeedImage) -> MacClipRecord? {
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

    func downloadRemoteImageForCache(sha: String, recordID: Int64) async {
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
                self.device.errorText = "Image unavailable"
                return
            }
            self.copyImageData(data)
        }
    }

    func copyImageData(_ data: Data) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: ImageFormat.detect(data).pasteboardType)
        ble.markLocalPasteboardChange()
        NSSound(named: "Tink")?.play()
    }

    func saveImageToDownloads(_ image: ClipFeedImage) {
        if FileManager.default.fileExists(atPath: image.fileURL.path) {
            saveImage(at: image.fileURL)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let url = await self.ensureImageFile(for: image) else {
                self.device.errorText = "No image to save"
                return
            }
            self.saveImage(at: url)
        }
    }

    func saveImage(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            device.errorText = "No image to save"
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
}
