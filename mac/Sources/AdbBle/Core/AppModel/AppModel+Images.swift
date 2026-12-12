import AppKit
import CryptoKit
import Foundation
import SwiftUI

extension AppModel {
    // MARK: - Image Synchronization & Management

    private func isCurrentImageDownload(_ sha256: String) -> Bool {
        inFlightImageDownload?.sha256 == sha256
    }

    private func clearImageDownloadIfCurrent(_ sha256: String) {
        if isCurrentImageDownload(sha256) {
            inFlightImageDownload = nil
        }
    }

    func handlePhoneImageAvailable(port: Int, size: Int, sha256: String, psm: Int = 0) {
        guard isSyncClipboardImagesEnabled else { return }
        guard size > 0, size <= Self.maxImageBytes else {
            appendLog("skipped oversized image (\(size / 1024) KB)")
            return
        }
        guard sha256 != lastSyncedImageSha256 else { return }
        guard inFlightImageDownload?.sha256 != sha256 else { return }
        inFlightImageDownload?.httpTask?.cancel()
        inFlightImageDownload?.l2capTask?.cancel()
        inFlightImageDownload = (sha256, nil, nil)
        phoneHttpPort = port
        phoneL2capPsm = psm
        let effectivePsm = psm

        let httpKey = PhoneHttp.httpKey(ip: endpoint?.ip ?? "", port: port)
        if let endpoint = self.endpoint, endpoint.isDiscovered, port > 0,
           !PhoneHttp.shouldSkipHttp(httpKey),
           let url = URL(string: "http://\(endpoint.ip):\(port)/clip/image") {
            appendLog("downloading image from phone (\(size / 1024) KB)…")
            var request = URLRequest(url: url)
            request.timeoutInterval = PhoneHttp.idleTimeout
            PhoneHttp.authorize(&request)

            let task = URLSession.shared.downloadTask(with: request) { [weak self] downloadedURL, response, error in
                if (error as NSError?)?.code == NSURLErrorCancelled { return }
                PhoneHttp.recordHttpStatus(httpKey, status: (response as? HTTPURLResponse)?.statusCode)
                guard let self else { return }
                let statusOk = (response as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } ?? false
                if let downloadedURL, statusOk {
                    let mime = Self.detectImageMime(at: downloadedURL)
                    let stagedURL = Self.persistTempImageFile(from: downloadedURL, mimeType: mime)
                    DispatchQueue.main.async {
                        guard self.isCurrentImageDownload(sha256) else {
                            // Superseded while downloading: the staged copy
                            // was already persisted above — delete it.
                            if let stagedURL { try? FileManager.default.removeItem(at: stagedURL) }
                            return
                        }
                        self.clearImageDownloadIfCurrent(sha256)
                        if let stagedURL {
                            self.lastSyncedImageSha256 = sha256
                            self.applyDownloadedImageFile(stagedURL, wireSha256: sha256, mimeType: mime)
                        } else {
                            self.appendLog("image download failed: empty payload")
                        }
                    }
                } else {
                    let reason = error?.localizedDescription ?? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
                    DispatchQueue.main.async {
                        guard self.isCurrentImageDownload(sha256) else { return }
                        if effectivePsm > 0 {
                            self.appendLog("Wi-Fi failed (\(reason)), falling back to BLE L2CAP…")
                            self.downloadImageViaL2cap(psm: effectivePsm, size: size, sha256: sha256)
                        } else {
                            self.clearImageDownloadIfCurrent(sha256)
                            self.appendLog("image download failed: \(reason)")
                        }
                    }
                }
            }
            inFlightImageDownload = (sha256, task, nil)
            task.resume()
        } else if effectivePsm > 0 {
            appendLog("downloading image via BLE L2CAP (\(size / 1024) KB)…")
            downloadImageViaL2cap(psm: effectivePsm, size: size, sha256: sha256)
        } else {
            // Neither transport ran; clear the placeholder so a later notify
            // for this sha can retry instead of being deduped forever.
            clearImageDownloadIfCurrent(sha256)
        }
    }

    func downloadImageViaL2cap(psm: Int, size: Int, sha256: String) {
        guard psm > 0 else { return }
        // Never spawn an orphaned fetch for a superseded image: its handle
        // would be lost and it would compete over L2CAP to completion.
        guard isCurrentImageDownload(sha256) else { return }
        let started = Date()
        let task = Task {
            guard let data = await ble.fetchViaL2cap(
                psm: UInt16(psm),
                path: "/clip/image",
                maxBytes: Self.maxImageBytes
            ), !data.isEmpty else {
                await MainActor.run {
                    guard isCurrentImageDownload(sha256) else { return }
                    clearImageDownloadIfCurrent(sha256)
                    appendLog("BLE L2CAP image download failed")
                }
                return
            }
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("l2cap_dl_\(UUID().uuidString).bin")
            do {
                try data.write(to: tmp, options: .atomic)
                let mime = Self.detectImageMime(at: tmp)
                let stagedURL = Self.persistTempImageFile(from: tmp, mimeType: mime)
                let elapsed = Date().timeIntervalSince(started)
                await MainActor.run {
                    guard isCurrentImageDownload(sha256) else {
                        try? FileManager.default.removeItem(at: tmp)
                        if let stagedURL { try? FileManager.default.removeItem(at: stagedURL) }
                        return
                    }
                    clearImageDownloadIfCurrent(sha256)
                    if let stagedURL {
                        lastSyncedImageSha256 = sha256
                        applyDownloadedImageFile(stagedURL, wireSha256: sha256, mimeType: mime, via: "BLE L2CAP (\(String(format: "%.1fs", elapsed)))")
                    } else {
                        try? FileManager.default.removeItem(at: tmp)
                        appendLog("BLE L2CAP image download failed: empty payload")
                    }
                }
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                await MainActor.run {
                    guard isCurrentImageDownload(sha256) else { return }
                    clearImageDownloadIfCurrent(sha256)
                    appendLog("BLE L2CAP image write failed: \(error.localizedDescription)")
                }
            }
        }
        if isCurrentImageDownload(sha256) {
            inFlightImageDownload?.l2capTask = task
        } else {
            // Superseded between the entry guard and here; never clobber the
            // newer download's slot, and don't let this fetch run orphaned.
            task.cancel()
        }
    }

    func applyDownloadedImageFile(_ fileURL: URL, wireSha256: String, mimeType: String, via: String? = nil) {
        let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let receivedAt = Date()
        phoneClipboardImageURL = fileURL
        phoneClipboardImageSize = fileSize
        phoneClipboardImageDate = receivedAt

        // Keep the image in the feed. Older files stay on disk until the feed
        // window evicts them, so every card can still preview and re-copy.
        let feedImage = ClipFeedImage(
            id: wireSha256,
            fileURL: fileURL,
            thumbnail: nil,
            dimensions: nil,
            byteCount: fileSize,
            date: receivedAt
        )
        clipFeedImages.removeAll { $0.id == wireSha256 }
        clipFeedImages.insert(feedImage, at: 0)
        trimFeedCaches()

        // Generate thumbnail + read pixel dimensions & original bytes off main thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var thumb: NSImage?
            var fullDims: CGSize?
            if let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) {
                if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                   let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
                   let h = props[kCGImagePropertyPixelHeight] as? CGFloat {
                    fullDims = CGSize(width: w, height: h)
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 160
                ]
                if let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    let size = NSSize(width: cgThumb.width, height: cgThumb.height)
                    thumb = NSImage(cgImage: cgThumb, size: size)
                    if fullDims == nil {
                        fullDims = CGSize(width: cgThumb.width, height: cgThumb.height)
                    }
                }
            }
            let pbData = try? Data(contentsOf: fileURL)

            DispatchQueue.main.async {
                guard let self else { return }

                // The feed row can finish its thumbnail even when a newer image
                // already took over the "latest image" slots.
                if let index = self.clipFeedImages.firstIndex(where: { $0.id == wireSha256 }) {
                    self.clipFeedImages[index].thumbnail = thumb
                    self.clipFeedImages[index].dimensions = fullDims
                }

                guard self.phoneClipboardImageURL == fileURL else { return }
                self.phoneClipboardImageThumbnail = thumb
                self.phoneClipboardImageDimensions = fullDims

                if let pbData, !pbData.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setData(pbData, forType: Self.pasteboardType(for: mimeType))
                    self.ble.markLocalPasteboardChange()
                }
                // Keep exact wire hash so identical phone notifications remain deduplicated.
                self.lastSyncedImageSha256 = wireSha256
                self.lastSync = Date()
                let suffix = via.map { " via \($0)" } ?? ""
                self.appendLog("copied image from phone (\(fileSize / 1024) KB)\(suffix) ✅")

                ClipboardNotifier.shared.notifyImage(tempFileURL: fileURL, source: self.deviceName ?? "Phone", sizeBytes: fileSize)
            }
        }
    }

    func copySyncedImageToPasteboard() {
        guard let url = phoneClipboardImageURL else { return }
        copyImage(at: url)
    }

    func copyImageToPasteboard(_ image: ClipFeedImage) {
        copyImage(at: image.fileURL)
    }

    private func copyImage(at url: URL) {
        guard let data = try? Data(contentsOf: url) else { return }
        let mime = Self.detectImageMime(at: url)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: Self.pasteboardType(for: mime))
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
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
        let dest = downloads.appendingPathComponent(filename)
        do {
            try FileManager.default.copyItem(at: url, to: dest)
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

    func handleMacImageDetected(_ rawData: Data, mimeType: String) {
        guard isSyncClipboardImagesEnabled else { return }
        pushMacClipImage(rawData, mimeType: mimeType, ignoreShaMatch: false)
    }

    func prepareAndPushMacImage(_ rawData: Data, mimeType: String, ignoreShaMatch: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outData: Data
            let outMime: String
            if mimeType == "image/tiff" {
                outData = Self.convertToPNG(rawData) ?? rawData
                outMime = "image/png"
            } else {
                outData = rawData
                outMime = mimeType
            }
            guard !outData.isEmpty, outData.count <= Self.maxImageBytes else {
                DispatchQueue.main.async {
                    self?.appendLog("skipped oversized image (\(outData.count / 1024) KB)")
                }
                return
            }
            let sha256 = Self.sha256Hex(outData)
            DispatchQueue.main.async {
                guard let self else { return }
                if !ignoreShaMatch && sha256 == self.lastSyncedImageSha256 { return }
                self.lastSyncedImageSha256 = sha256
                self.appendLog("pushing image to phone (\(outData.count / 1024) KB)…")
                self.pushImageToPhone(outData, mimeType: outMime, sha256: sha256)
            }
        }
    }

    func pushImageToPhone(_ imageData: Data, mimeType: String = "image/png", sha256: String, isRetry: Bool = false) {
        // Fast path: cached port/psm from notif-config / last image-notify. A stale
        // port fails HTTP, falls back to L2CAP with the cached PSM, and only if
        // that also fails does retryAfterReconnect re-request fresh port/psm
        // (isRetry=true skips this path).
        if !isRetry {
            if let endpoint = self.endpoint, endpoint.isDiscovered, phoneHttpPort > 0 {
                uploadImageToPhone(
                    imageData, mimeType: mimeType, ip: endpoint.ip, port: phoneHttpPort,
                    psm: phoneL2capPsm, sha256: sha256, isRetry: isRetry
                )
                return
            }
            if phoneL2capPsm > 0 {
                uploadImageViaL2cap(imageData, mimeType: mimeType, psm: phoneL2capPsm, sha256: sha256, isRetry: isRetry)
                return
            }
        }
        ble.requestImagePushPort { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let info):
                self.phoneHttpPort = info.port
                self.phoneL2capPsm = info.psm
                let effectivePsm = info.psm
                if let endpoint = self.endpoint, endpoint.isDiscovered, info.port > 0 {
                    self.uploadImageToPhone(
                        imageData,
                        mimeType: mimeType,
                        ip: endpoint.ip,
                        port: info.port,
                        psm: effectivePsm,
                        sha256: sha256,
                        isRetry: isRetry
                    )
                } else if effectivePsm > 0 {
                    self.uploadImageViaL2cap(imageData, mimeType: mimeType, psm: effectivePsm, sha256: sha256, isRetry: isRetry)
                } else {
                    self.appendLog("failed uploading image: neither Wi-Fi HTTP nor L2CAP available")
                }
            case .failure(let err):
                self.appendLog("failed getting image push port: \(err.localizedDescription)")
                if !isRetry {
                    self.retryAfterReconnect { [weak self] in
                        self?.pushImageToPhone(imageData, mimeType: mimeType, sha256: sha256, isRetry: true)
                    }
                } else {
                    self.errorText = err.localizedDescription
                }
            }
        }
    }

    func uploadImageToPhone(_ imageData: Data, mimeType: String, ip: String, port: Int, psm: Int, sha256: String, isRetry: Bool = false) {
        let httpKey = PhoneHttp.httpKey(ip: ip, port: port)
        if psm > 0, PhoneHttp.shouldSkipHttp(httpKey) {
            uploadImageViaL2cap(imageData, mimeType: mimeType, psm: psm, sha256: sha256, isRetry: isRetry)
            return
        }
        let urlStr = "http://\(ip):\(port)/clip/image"
        guard let url = URL(string: urlStr) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        request.setValue(sha256, forHTTPHeaderField: "X-SHA256")
        request.timeoutInterval = PhoneHttp.idleTimeout
        PhoneHttp.authorize(&request)

        URLSession.shared.uploadTask(with: request, from: imageData) { [weak self] _, response, error in
            if (error as NSError?)?.code != NSURLErrorCancelled {
                PhoneHttp.recordHttpStatus(httpKey, status: (response as? HTTPURLResponse)?.statusCode)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if let httpRes = response as? HTTPURLResponse, (200...299).contains(httpRes.statusCode) {
                    self.lastSyncedImageSha256 = sha256
                    self.lastSync = Date()
                    self.appendLog("pushed image to phone (\(imageData.count / 1024) KB) ✅")
                } else {
                    let reason = error?.localizedDescription ?? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
                    if psm > 0 {
                        self.appendLog("Wi-Fi upload failed (\(reason)), trying BLE L2CAP…")
                        self.uploadImageViaL2cap(imageData, mimeType: mimeType, psm: psm, sha256: sha256, isRetry: isRetry)
                    } else {
                        self.appendLog("failed uploading image: \(reason)")
                        if !isRetry {
                            self.retryAfterReconnect { [weak self] in
                                self?.pushImageToPhone(imageData, mimeType: mimeType, sha256: sha256, isRetry: true)
                            }
                        } else {
                            self.errorText = reason
                        }
                    }
                }
            }
        }.resume()
    }

    func uploadImageViaL2cap(_ imageData: Data, mimeType: String, psm: Int, sha256: String, isRetry: Bool = false) {
        guard psm > 0 else { return }
        let started = Date()
        Task { [weak self] in
            guard let self else { return }
            guard let _ = await self.ble.uploadViaL2cap(
                psm: UInt16(psm),
                path: "/clip/image",
                mimeType: mimeType,
                body: imageData
            ) else {
                await MainActor.run {
                    self.appendLog("failed uploading image via BLE L2CAP")
                    if !isRetry {
                        self.retryAfterReconnect { [weak self] in
                            self?.pushImageToPhone(imageData, mimeType: mimeType, sha256: sha256, isRetry: true)
                        }
                    } else {
                        self.errorText = "BLE L2CAP image upload failed"
                    }
                }
                return
            }
            let elapsed = Date().timeIntervalSince(started)
            await MainActor.run {
                self.lastSyncedImageSha256 = sha256
                self.lastSync = Date()
                self.appendLog("pushed image to phone (\(imageData.count / 1024) KB) via BLE L2CAP (\(String(format: "%.1fs", elapsed))) ✅")
            }
        }
    }

    static func persistTempImageFile(from downloadedURL: URL, mimeType: String) -> URL? {
        let fileSize = (try? downloadedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard fileSize > 0 else { return nil }
        let ext = mimeType == "image/jpeg" ? "jpg" : (mimeType == "image/webp" ? "webp" : "png")
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("synced_clip_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6)).\(ext)")
        do {
            try FileManager.default.moveItem(at: downloadedURL, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    static func detectImageMime(at url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "image/png" }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 12)) ?? Data()
        if header.count >= 3 && header[0] == 0xFF && header[1] == 0xD8 && header[2] == 0xFF {
            return "image/jpeg"
        }
        if header.count >= 12,
           let riff = String(data: header.prefix(4), encoding: .ascii), riff == "RIFF",
           let webp = String(data: header.suffix(4), encoding: .ascii), webp == "WEBP" {
            return "image/webp"
        }
        return "image/png"
    }

    static func pasteboardType(for mimeType: String) -> NSPasteboard.PasteboardType {
        switch mimeType {
        case "image/jpeg": return NSPasteboard.PasteboardType("public.jpeg")
        case "image/webp": return NSPasteboard.PasteboardType("org.webmproject.webp")
        default: return .png
        }
    }

    static func convertToPNG(_ data: Data) -> Data? {
        if let rep = NSBitmapImageRep(data: data) {
            return rep.representation(using: .png, properties: [:])
        }
        return nil
    }

    static func sha256Hex(_ data: Data) -> String {
        let hash = SHA256.hash(data: data)
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    /// Pull-to-refresh of the clipboard list (triggered by a two-finger swipe up).
    func refreshClipboard(isRetry: Bool = false) {
        guard bluetoothOK else {
            errorText = "Bluetooth is \(bluetoothText)"
            return
        }
        guard !isClipOperating else { return }

        isRefreshing = true
        if !isRetry {
            appendLog(isGattConnected ? "refreshing clipboard list…" : "connecting to phone…")
        }
        withClipWatchdog(actionName: "Clipboard refresh") { [weak self] finish in
            guard let self else { finish(); return }
            self.ble.readHistory { [weak self] result in
                guard let self else { finish(); return }
                switch result {
                case .success(let items):
                    finish()
                    self.isRefreshing = false
                    let limit = self.clipHistoryLimit
                    self.clipboardHistory = Array(items.prefix(limit))
                    self.clipHistoryStamp = Date()
                    // The phone's newest entry is authoritative: keep the top card
                    // in step with the refreshed list instead of leaving it stale.
                    let visible = self.filterMacPushes ? items.filter { !self.isMacPushed($0) } : items
                    self.phoneClipboard = visible.first ?? ""
                    // History arrives newest-first without timestamps. Anchor the
                    // entries we have not seen live so text and images stay merged.
                    for (index, text) in self.clipboardHistory.enumerated()
                    where self.clipTextDates[text] == nil {
                        self.clipTextDates[text] = self.clipHistoryStamp
                            .addingTimeInterval(-Double(index + 1) * 0.05)
                    }
                    self.trimFeedCaches()
                    let visibleCount = visible.count
                    self.appendLog(visibleCount == 0 ? "phone history is empty" : "loaded \(visibleCount) history items")
                case .failure(let err):
                    if !isRetry {
                        self.appendLog("re-connecting to phone…")
                        finish()
                        self.refreshClipboard(isRetry: true)
                    } else {
                        finish()
                        self.isRefreshing = false
                        self.errorText = err.localizedDescription
                        self.appendLog("refresh error: \(err.localizedDescription)")
                    }
                }
            }
        }
    }

    func copyHistoryItem(_ item: String) {
        copyToMacPasteboard(item)
        appendLog("copied item to clipboard")
    }
}
