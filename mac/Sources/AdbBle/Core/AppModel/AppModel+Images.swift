import AppKit
import CryptoKit
import Foundation
import SwiftUI

extension AppModel {
    // MARK: - Image Synchronization & Management

    func handlePhoneImageAvailable(port: Int, size: Int, sha256: String) {
        guard isSyncClipboardImagesEnabled || isAutoSyncScreenshotsEnabled else { return }
        guard size > 0, size <= Self.maxImageBytes else {
            appendLog("skipped oversized image (\(size / 1024) KB)")
            return
        }
        guard sha256 != lastSyncedImageSha256 else { return }
        guard let endpoint = self.endpoint, endpoint.isDiscovered else { return }
        appendLog("downloading image from phone (\(size / 1024) KB)…")

        let urlStr = "http://\(endpoint.ip):\(port)/clip/image"
        guard let url = URL(string: urlStr) else { return }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        PhoneHttp.authorize(&request)

        URLSession.shared.downloadTask(with: request) { [weak self] downloadedURL, _, error in
            guard let self else { return }
            if let downloadedURL {
                let mime = Self.detectImageMime(at: downloadedURL)
                let stagedURL = Self.persistTempImageFile(from: downloadedURL, mimeType: mime)
                DispatchQueue.main.async {
                    if let stagedURL {
                        self.lastSyncedImageSha256 = sha256
                        self.applyDownloadedImageFile(stagedURL, wireSha256: sha256, mimeType: mime)
                    } else {
                        self.appendLog("image download failed: empty payload")
                    }
                }
            } else if let error = error {
                DispatchQueue.main.async {
                    if self.isAdbConnected {
                        self.appendLog("direct Wi-Fi failed, trying ADB forward fallback…")
                        self.downloadImageViaAdbForward(phonePort: port, sha256: sha256)
                    } else {
                        self.appendLog("image download failed: \(error.localizedDescription)")
                    }
                }
            }
        }.resume()
    }

    func downloadImageViaAdbForward(phonePort: Int, sha256: String) {
        Task {
            guard let endpoint else { return }
            do {
                _ = try await adb.forward(localPort: 41931, remotePort: phonePort, endpoint: endpoint)
                let localUrl = URL(string: "http://127.0.0.1:41931/clip/image")!
                var request = URLRequest(url: localUrl)
                PhoneHttp.authorize(&request)
                let (downloadedURL, _) = try await URLSession.shared.download(for: request)
                let mime = Self.detectImageMime(at: downloadedURL)
                let stagedURL = Self.persistTempImageFile(from: downloadedURL, mimeType: mime)
                await MainActor.run {
                    if let stagedURL {
                        self.lastSyncedImageSha256 = sha256
                        self.applyDownloadedImageFile(stagedURL, wireSha256: sha256, mimeType: mime)
                    }
                }
            } catch {
                await MainActor.run {
                    self.appendLog("ADB image forward failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func applyDownloadedImageFile(_ fileURL: URL, wireSha256: String, mimeType: String) {
        if let oldURL = phoneClipboardImageURL, oldURL != fileURL {
            try? FileManager.default.removeItem(at: oldURL)
        }

        let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        phoneClipboardImageURL = fileURL
        phoneClipboardImageSize = fileSize
        phoneClipboardImageDate = Date()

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
                guard let self, self.phoneClipboardImageURL == fileURL else { return }
                self.phoneClipboardImageThumbnail = thumb
                self.phoneClipboardImageDimensions = fullDims

                if let pbData, !pbData.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setData(pbData, forType: Self.pasteboardType(for: mimeType))
                    self.lastMacClipboardChange = NSPasteboard.general.changeCount
                    self.ble.markLocalPasteboardChange()
                }
                // Keep exact wire hash so identical phone notifications remain deduplicated.
                self.lastSyncedImageSha256 = wireSha256
                self.lastSync = Date()
                self.appendLog("copied image from phone (\(fileSize / 1024) KB) ✅")

                ClipboardNotifier.shared.notifyImage(tempFileURL: fileURL, source: self.deviceName ?? "Phone", sizeBytes: fileSize)
            }
        }
    }

    func copySyncedImageToPasteboard() {
        guard let url = phoneClipboardImageURL,
              let data = try? Data(contentsOf: url) else { return }
        let mime = Self.detectImageMime(at: url)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: Self.pasteboardType(for: mime))
        lastMacClipboardChange = NSPasteboard.general.changeCount
        ble.markLocalPasteboardChange()
        NSSound(named: "Tink")?.play()
    }

    func saveImageToDownloads() {
        guard let url = phoneClipboardImageURL, FileManager.default.fileExists(atPath: url.path) else {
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
        guard let url = phoneClipboardImageURL, FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.open(url)
    }

    func handleMacImageDetected(_ rawData: Data, mimeType: String) {
        guard isSyncClipboardImagesEnabled else { return }
        prepareAndPushMacImage(rawData, mimeType: mimeType, ignoreShaMatch: false)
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

    func pushImageToPhone(_ imageData: Data, mimeType: String = "image/png", sha256: String) {
        ble.requestImagePushPort { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let port):
                guard let endpoint = self.endpoint, endpoint.isDiscovered else { return }
                self.uploadImageToPhone(imageData, mimeType: mimeType, ip: endpoint.ip, port: port, sha256: sha256)
            case .failure(let err):
                self.appendLog("failed getting image push port: \(err.localizedDescription)")
            }
        }
    }

    func uploadImageToPhone(_ imageData: Data, mimeType: String, ip: String, port: Int, sha256: String) {
        let urlStr = "http://\(ip):\(port)/clip/image"
        guard let url = URL(string: urlStr) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        request.setValue(sha256, forHTTPHeaderField: "X-SHA256")
        request.timeoutInterval = 8
        PhoneHttp.authorize(&request)

        URLSession.shared.uploadTask(with: request, from: imageData) { [weak self] _, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let httpRes = response as? HTTPURLResponse, (200...299).contains(httpRes.statusCode) {
                    self.lastSyncedImageSha256 = sha256
                    self.lastSync = Date()
                    self.appendLog("pushed image to phone (\(imageData.count / 1024) KB) ✅")
                } else if let error = error {
                    let nsErr = error as NSError
                    if nsErr.domain == NSURLErrorDomain,
                       nsErr.code == NSURLErrorTimedOut || nsErr.code == NSURLErrorCannotConnectToHost
                    {
                        self.appendLog("failed uploading image: phone (\(ip)) unreachable on Wi-Fi")
                    } else {
                        self.appendLog("failed uploading image: \(error.localizedDescription)")
                    }
                }
            }
        }.resume()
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
                    self.clipboardHistory = items
                    // The phone's newest entry is authoritative: keep the top card
                    // in step with the refreshed list instead of leaving it stale.
                    let visible = self.filterMacPushes ? items.filter { !self.isMacPushed($0) } : items
                    self.phoneClipboard = visible.first ?? ""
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
