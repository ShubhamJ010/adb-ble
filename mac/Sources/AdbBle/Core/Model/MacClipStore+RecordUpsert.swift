import CryptoKit
import Foundation
import SQLite3

extension MacClipStore {
    func upsertRemoteQuickImage(
        deviceID: String,
        seq: Int64,
        lastCopiedAtMs: Int64,
        sha: String,
        byteSize: Int,
        displayName: String? = nil
    ) -> (record: MacClipRecord?, changed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard seq > 0, ClipImagePath.isValidSHA(sha) else { return (nil, false) }
        let key = "i:" + sha
        let now = nowProvider()
        if let existing = findRowLocked(device: deviceID, dedupeKey: key) {
            if existing.remoteSeq == seq {
                // A delta row may have landed before the quick-lane frame. Let
                // the quick path copy/download it once; after that the cache path
                // is set and duplicate frames stay no-ops.
                if existing.localImagePath == nil {
                    if let cached = existingImageURLLocked(sha: sha) {
                        updateLocalImagePathLocked(existing.id, path: cached.path)
                    }
                    let refreshed = rowByIDLocked(existing.id) ?? existing
                    return (refreshed, true)
                }
                return (existing, false)
            }
            deleteRowLocked(existing.id)
            let replaced = insertRemoteImageLocked(RemoteImageInsert(
                deviceID: deviceID,
                seq: seq,
                key: key,
                sha: sha,
                byteSize: byteSize,
                lastCopiedAtMs: lastCopiedAtMs,
                firstCopiedAtMs: existing.firstCopiedAtMs,
                copyCount: existing.copyCount + 1,
                pinned: existing.isPinned,
                displayName: displayName ?? existing.displayName,
                localImagePath: existing.localImagePath
            ))
            pruneLocked(now)
            return (replaced, true)
        }
        if let collision = findRowLocked(device: deviceID, remoteSeq: seq) {
            deleteRowLocked(collision.id)
        }
        let cached = existingImageURLLocked(sha: sha)?.path
        let inserted = insertRemoteImageLocked(RemoteImageInsert(
            deviceID: deviceID,
            seq: seq,
            key: key,
            sha: sha,
            byteSize: byteSize,
            lastCopiedAtMs: lastCopiedAtMs,
            firstCopiedAtMs: lastCopiedAtMs,
            copyCount: 1,
            pinned: false,
            displayName: displayName,
            localImagePath: cached
        ))
        pruneLocked(now)
        return (inserted, true)
    }

    @discardableResult
    func upsertRemoteWireItem(deviceID: String, item: ClipWireItem) -> MacClipRecord? {
        lock.lock()
        defer { lock.unlock() }
        let saved = upsertRemoteWireItemLocked(deviceID: deviceID, item: item)
        if saved != nil {
            pruneLocked(nowProvider())
        }
        return saved
    }

    /// Batches a delta-sync page inside one SQLite transaction and prunes once.
    @discardableResult
    func upsertRemoteWireItems(deviceID: String, items: [ClipWireItem]) -> Int {
        guard !items.isEmpty else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        exec("BEGIN IMMEDIATE")
        var count = 0
        for item in items where upsertRemoteWireItemLocked(deviceID: deviceID, item: item) != nil {
            count += 1
        }
        exec("COMMIT")
        pruneLocked(nowProvider())
        return count
    }

    func upsertRemoteWireItemLocked(deviceID: String, item: ClipWireItem) -> MacClipRecord? {
        guard item.seq > 0, !item.dedupeKey.isEmpty else { return nil }
        if let collision = findRowLocked(device: deviceID, remoteSeq: item.seq),
           collision.dedupeKey != item.dedupeKey {
            deleteRowLocked(collision.id)
        }
        let existing = findRowLocked(device: deviceID, dedupeKey: item.dedupeKey)
        let cached: String?
        if existing?.localImagePath != nil {
            cached = existing?.localImagePath
        } else if item.kind == ClipKind.image, item.dedupeKey.hasPrefix("i:") {
            let sha = String(item.dedupeKey.dropFirst(2))
            cached = existingImageURLLocked(sha: sha)?.path
        } else {
            cached = nil
        }
        let record = MacClipRecord(
            id: existing?.id ?? 0,
            seq: item.seq,
            sourceDeviceID: deviceID,
            remoteSeq: item.seq,
            dedupeKey: item.dedupeKey,
            kind: item.kind,
            contentSubtype: item.contentSubtype,
            origin: item.origin,
            firstCopiedAtMs: item.firstCopiedAtMs,
            lastCopiedAtMs: item.lastCopiedAtMs,
            copyCount: max(1, item.copyCount),
            textBody: item.textBody,
            previewText: item.previewText,
            mimeType: item.mimeType,
            byteSize: item.byteSize,
            fileName: item.fileName,
            displayName: item.displayName,
            width: item.width,
            height: item.height,
            sourceApp: item.sourceApp,
            isSensitive: item.isSensitive,
            isPinned: item.isPinned,
            linkTitle: existing?.linkTitle,
            localImagePath: cached
        )
        return existing != nil ? updateLocked(record) : insertLocked(record)
    }

    // MARK: - Reads / mutations

    func allRecords() -> [MacClipRecord] {
        lock.lock()
        defer { lock.unlock() }
        return queryRowsLocked(
            "SELECT \(Self.columns) FROM clip_items ORDER BY last_copied_at_ms DESC, id DESC",
            bindings: nil
        )
    }

    func recordByID(_ id: Int64) -> MacClipRecord? {
        lock.lock()
        defer { lock.unlock() }
        return rowByIDLocked(id)
    }

    func updateLocalImagePath(_ id: Int64, path: String?) {
        lock.lock()
        defer { lock.unlock() }
        updateLocalImagePathLocked(id, path: path)
    }

    func updateImageDimensions(_ id: Int64, width: Int, height: Int) {
        lock.lock()
        defer { lock.unlock() }
        exec(
            "UPDATE clip_items SET width=?, height=? WHERE id=?",
            bindings: { stmt in
                sqlite3_bind_int64(stmt, 1, Int64(width))
                sqlite3_bind_int64(stmt, 2, Int64(height))
                sqlite3_bind_int64(stmt, 3, id)
            }
        )
    }

    func setPinned(_ id: Int64, pinned: Bool) {
        lock.lock()
        defer { lock.unlock() }
        exec(
            "UPDATE clip_items SET is_pinned=? WHERE id=?",
            bindings: { stmt in
                sqlite3_bind_int(stmt, 1, pinned ? 1 : 0)
                sqlite3_bind_int64(stmt, 2, id)
            }
        )
        pruneLocked(nowProvider())
    }

    func prune() {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(nowProvider())
    }

    func clearAll() {
        lock.lock()
        exec("DELETE FROM clip_items")
        exec("DELETE FROM sync_cursors")
        let images = (try? FileManager.default.contentsOfDirectory(
            at: imageDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        let thumbs = (try? FileManager.default.contentsOfDirectory(
            at: thumbnailDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        lock.unlock()

        for file in images {
            try? FileManager.default.removeItem(at: file)
        }
        for file in thumbs {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func seedRecords(_ records: [MacClipRecord]) {
        lock.lock()
        defer { lock.unlock() }
        exec("DELETE FROM clip_items")
        for record in records {
            insertLocked(record, explicitID: record.id > 0 ? record.id : nil)
        }
    }

    // MARK: - Image cache

    func existingImageURL(sha: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return existingImageURLLocked(sha: sha)
    }

    func cacheImage(_ data: Data, sha: String, mimeType: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return writeCacheFileLocked(data: data, sha: sha, mimeType: mimeType)
    }

    func existingThumbnailURL(sha: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard ClipImagePath.isValidSHA(sha) else { return nil }
        let url = thumbnailDirectory.appendingPathComponent("\(sha).jpg")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    @discardableResult
    func cacheThumbnail(_ data: Data, sha: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard !data.isEmpty, ClipImagePath.isValidSHA(sha) else { return nil }
        let url = thumbnailDirectory.appendingPathComponent("\(sha).jpg")
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return url
        }
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    func existingImageURLLocked(sha: String) -> URL? {
        guard ClipImagePath.isValidSHA(sha) else { return nil }
        for ext in ["png", "jpg", "webp"] {
            let url = imageDirectory.appendingPathComponent("\(sha).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    func writeCacheFileLocked(data: Data, sha: String, mimeType: String) -> URL? {
        let ext: String
        if mimeType.contains("jpeg") {
            ext = "jpg"
        } else if mimeType.contains("webp") {
            ext = "webp"
        } else {
            ext = "png"
        }
        let url = imageDirectory.appendingPathComponent("\(sha).\(ext)")
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return url
        }
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    static func isContentAddressedName(_ name: String) -> Bool {
        let chars = Array(name)
        guard chars.count >= 66 else { return false }
        let hex = chars.prefix(64).allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }
        return hex && chars[64] == "."
    }

    // MARK: - Prune

    func pruneLocked(_ nowMs: Int64) {
        let cutoff = nowMs - Int64(retentionHoursValue) * 3600_000
        let maxReasonableTs = nowMs + 86_400_000
        exec(
            "DELETE FROM clip_items WHERE last_copied_at_ms > ? OR (is_pinned=0 AND last_copied_at_ms < ?)",
            bindings: { stmt in
                sqlite3_bind_int64(stmt, 1, maxReasonableTs)
                sqlite3_bind_int64(stmt, 2, cutoff)
            }
        )
        exec("""
            DELETE FROM clip_items WHERE is_pinned=0 AND id IN (
                SELECT id FROM clip_items WHERE is_pinned=0
                ORDER BY last_copied_at_ms DESC, id DESC
                LIMIT -1 OFFSET \(ClipConstants.maxRows)
            )
            """)
        pruneImageCacheLocked(nowMs: nowMs)
    }

    static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

}
