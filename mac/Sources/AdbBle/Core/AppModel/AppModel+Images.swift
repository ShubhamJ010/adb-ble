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
    // MARK: - Phone -> Mac

    private static let clipImagePath = "/clip/image"

    func handlePhoneImageAvailable(port: Int, size: Int, sha256: String, psm: Int = 0) {
        // Mirror live: BLE clipboard auto-sync paused (ADR-0014); native
        // clipboard is text-only, images resume after the mirror stops.
        guard !isMirrorLive else { return }
        guard isSyncClipboardImagesEnabled else { return }
        guard size > 0, size <= Self.maxImageBytes else {
            appendLog("skipped oversized image (\(size / 1024) KB)")
            return
        }
        guard sha256 != lastSyncedImageSha256, inFlightImageSha256 != sha256 else { return }
        inFlightImageTask?.cancel()
        inFlightImageSha256 = sha256
        if port > 0 { phoneHttpPort = port }

        let routes = downloadRoutes(port: port, psm: psm)
        inFlightImageTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let fetched = await self.fetchImage(from: routes)
            guard let fetched else {
                self.finishDownload(sha256, log: "image download failed")
                return
            }
            guard self.inFlightImageSha256 == sha256 else { return }
            let format = ImageFormat.detect(fetched.data)
            guard let fileURL = Self.stageImage(fetched.data, format: format) else {
                self.finishDownload(sha256, log: "image download failed: could not write file")
                return
            }
            self.inFlightImageSha256 = nil
            self.applyDownloadedImage(fileURL, data: fetched.data, format: format, wireSha256: sha256, via: fetched.route.label)
        }
    }

    private func finishDownload(_ sha256: String, log: String) {
        guard inFlightImageSha256 == sha256 else { return }
        inFlightImageSha256 = nil
        appendLog(log)
    }

    private func downloadRoutes(port: Int, psm: Int) -> [ClipImageRoute] {
        var routes: [ClipImageRoute] = []
        if let endpoint, endpoint.isDiscovered, port > 0,
           !PhoneHttp.shouldSkipHttp(PhoneHttp.httpKey(ip: endpoint.ip, port: port)) {
            routes.append(.http(ip: endpoint.ip, port: port))
        }
        if psm > 0 { routes.append(.l2cap(psm: UInt16(psm))) }
        return routes
    }

    private func fetchImage(from routes: [ClipImageRoute]) async -> (route: ClipImageRoute, data: Data)? {
        for route in routes {
            switch route {
            case .http(let ip, let port):
                guard let url = URL(string: "http://\(ip):\(port)\(Self.clipImagePath)") else { continue }
                if let data = await httpImage(url, key: PhoneHttp.httpKey(ip: ip, port: port), method: "GET") {
                    return (route, data)
                }
            case .l2cap(let psm):
                if let data = await ble.fetchViaL2cap(
                    psm: psm,
                    path: Self.clipImagePath,
                    maxBytes: Self.maxImageBytes
                ), !data.isEmpty {
                    return (route, data)
                }
            }
        }
        return nil
    }

    private func applyDownloadedImage(
        _ fileURL: URL,
        data: Data,
        format: ImageFormat,
        wireSha256: String,
        via: String
    ) {
        let receivedAt = Date()
        phoneClipboardImageURL = fileURL

        // Older files stay on disk until the feed window evicts them, so every
        // card can still preview and re-copy.
        clipFeedImages.removeAll { $0.id == wireSha256 }
        clipFeedImages.insert(
            ClipFeedImage(
                id: wireSha256,
                fileURL: fileURL,
                thumbnail: nil,
                dimensions: nil,
                byteCount: data.count,
                date: receivedAt
            ),
            at: 0
        )
        trimFeedCaches()

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: format.pasteboardType)
        ble.markLocalPasteboardChange()

        // Keep the wire hash so identical phone notifications stay deduplicated.
        lastSyncedImageSha256 = wireSha256
        lastSync = receivedAt
        appendLog("copied image from phone (\(data.count / 1024) KB) via \(via) ✅")
        MacNotificationHub.shared.notifyImage(
            tempFileURL: fileURL,
            source: deviceName ?? "Phone",
            sizeBytes: data.count
        )
        loadImageDetails(fileURL, wireSha256: wireSha256)
    }

    /// Thumbnail and pixel size for the feed card, off the main thread.
    private func loadImageDetails(_ fileURL: URL, wireSha256: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var thumbnail: NSImage?
            var dimensions: CGSize?
            if let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) {
                if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                   let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
                   let height = props[kCGImagePropertyPixelHeight] as? CGFloat {
                    dimensions = CGSize(width: width, height: height)
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 160
                ]
                if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    thumbnail = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    dimensions = dimensions ?? CGSize(width: cg.width, height: cg.height)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                guard let index = self.clipFeedImages.firstIndex(where: { $0.id == wireSha256 }) else { return }
                self.clipFeedImages[index].thumbnail = thumbnail
                self.clipFeedImages[index].dimensions = dimensions
            }
        }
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

    private func requestImagePort() async -> (port: Int, psm: Int)? {
        await withCheckedContinuation { continuation in
            ble.requestImagePushPort { result in
                continuation.resume(returning: try? result.get())
            }
        }
    }

    private func sendImage(_ route: ClipImageRoute, data: Data, format: ImageFormat) async -> Bool {
        switch route {
        case .http(let ip, let port):
            guard let url = URL(string: "http://\(ip):\(port)\(Self.clipImagePath)") else { return false }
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
                path: Self.clipImagePath,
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

    // MARK: - Pasteboard, feed and files

    func copyImageToPasteboard(_ image: ClipFeedImage) {
        copyImage(at: image.fileURL)
    }

    private func copyImage(at url: URL) {
        guard let data = try? Data(contentsOf: url) else { return }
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
        saveImage(at: url)
    }

    func saveImageToDownloads(_ image: ClipFeedImage) {
        saveImage(at: image.fileURL)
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
        openImage(at: image.fileURL)
    }

    private func openImage(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Encoding helpers

    static func stageImage(_ data: Data, format: ImageFormat) -> URL? {
        guard !data.isEmpty else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("synced_clip_\(UUID().uuidString.prefix(8)).\(format.fileExtension)")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    static func convertToPNG(_ data: Data) -> Data? {
        NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
