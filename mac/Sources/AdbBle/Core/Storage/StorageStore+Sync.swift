import Foundation

extension StorageStore {
    func recordStorageSync(folder: String, download: Bool, bytes: Int64, rate: Double?) {
        guard isStorageHeadless, bytes > 0 else { return }
        storageLastActivity = Date()
        // Transfer after Done = new session. Old total/rate must not leak in.
        if storageSyncDone { resetStorageSync() }
        let started = !storageSyncActive
        if started {
            storageSyncFolder = folder
            storageSyncDownload = download
        } else if folder != storageSyncFolder || download != storageSyncDownload {
            storageSyncMulti = true
        }
        storageSyncBytes += bytes
        if let rate { storageSyncRate = rate }
        storageSyncActive = true
        storageSyncDone = false
        if started, isHeadlessSyncNotifyEnabled {
            MacNotificationHub.shared.notifyText(
                title: "Sync started",
                body: download ? "\(folder) to this Mac" : "This Mac to \(folder)")
        }
        let settleSeconds = max(1, headlessSettleSeconds)
        storageSyncSettle?.cancel()
        storageSyncSettle = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(settleSeconds))
            guard !Task.isCancelled, let self, self.isStorageHeadless, self.storageSyncActive else { return }
            self.storageSyncActive = false
            self.storageSyncDone = true
            self.storageSyncNotifiedComplete = true
            self.appendHeadlessSyncRecord(bytes: self.storageSyncBytes, folder: self.storageSyncFolder, failed: false)
            if self.isHeadlessSyncNotifyEnabled {
                let total = Self.syncBytesText(self.storageSyncBytes)
                MacNotificationHub.shared.notifyText(
                    title: "Sync complete",
                    body: self.storageSyncMulti
                        ? "\(total) copied over headless WebDAV"
                        : (download
                            ? "\(total) copied from \(folder)"
                            : "\(total) copied to \(folder)"))
            }
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, self.isStorageHeadless, self.storageSyncDone else { return }
            self.resetStorageSync()
        }
    }

    /// Flushes a headless summary on unmount so fast scripts (which unmount
    /// before the 5s settle timer) and 0-byte checks still record and notify.

    func flushHeadlessSyncSummary() {
        // Folder sync rules emit their own real status/error summary; skipping here
        // avoids a false "up to date" log when a dry-run or failed rule tears down WebDAV.
        guard dependencies?.activeFolderSyncId() == nil else { return }
        if storageSyncBytes > 0 {
            let folder = storageSyncFolder ?? "storage"
            let total = Self.syncBytesText(storageSyncBytes)
            appendHeadlessSyncRecord(bytes: storageSyncBytes, folder: storageSyncFolder, failed: false)
            storageSyncNotifiedComplete = true
            let body = storageSyncMulti
                ? "\(total) copied over headless WebDAV"
                : (storageSyncDownload ? "\(total) copied from \(folder)" : "\(total) copied to \(folder)")
            if isHeadlessSyncNotifyEnabled {
                MacNotificationHub.shared.notifyText(title: "Sync complete", body: body)
            }
            appendLog("headless sync complete · \(body)")
        } else if storageHeadlessAccessed {
            appendHeadlessSyncRecord(bytes: 0, folder: nil, failed: false)
            storageSyncNotifiedComplete = true
            if isHeadlessSyncNotifyEnabled {
                MacNotificationHub.shared.notifyText(title: "Sync checked", body: "Up to date")
            }
            appendLog("headless sync checked · up to date")
        }
    }

    func appendHeadlessSyncRecord(bytes: Int64, folder: String?, failed: Bool) {
        let record = HeadlessSyncRecord(date: Date(), bytes: bytes, folder: folder, failed: failed)
        headlessSyncHistory = HeadlessSyncRecord.append(record, to: headlessSyncHistory)
        HeadlessSyncRecord.save(headlessSyncHistory)
    }

    private static func syncBytesText(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useMB, .useGB]
        return formatter.string(fromByteCount: bytes)
    }

    func resetStorageSync() {
        storageSyncSettle?.cancel()
        storageSyncSettle = nil
        storageSyncFolder = nil
        storageSyncMulti = false
        storageSyncDownload = false
        storageSyncBytes = 0
        storageSyncRate = nil
        storageSyncActive = false
        storageSyncDone = false
    }
}

/// Persisted summary of a headless WebDAV session (rclone/script backup).
struct HeadlessSyncRecord: Codable, Equatable, Identifiable {
    let date: Date
    let bytes: Int64
    let folder: String?
    let failed: Bool

    var id: TimeInterval { date.timeIntervalSince1970 }

    private static let defaultsKey = "headlessSyncHistory"
    private static let maxCount = 5

    var resultText: String {
        if failed { return "Failed" }
        guard bytes > 0 else { return "Up to date" }
        return Self.bytesFormatter.string(fromByteCount: bytes)
    }

    static func append(_ record: HeadlessSyncRecord, to existing: [HeadlessSyncRecord]) -> [HeadlessSyncRecord] {
        Array(([record] + existing).prefix(maxCount))
    }

    static func load(defaults: UserDefaults = .standard) -> [HeadlessSyncRecord] {
        guard let data = defaults.data(forKey: defaultsKey),
              let records = try? JSONDecoder().decode([HeadlessSyncRecord].self, from: data) else {
            return []
        }
        return Array(records.prefix(maxCount))
    }

    static func save(_ records: [HeadlessSyncRecord], defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(Array(records.prefix(maxCount))) {
            defaults.set(data, forKey: defaultsKey)
        }
    }

    private static let bytesFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        return formatter
    }()
}
