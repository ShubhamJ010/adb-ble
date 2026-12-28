import CryptoKit
import Foundation
import SQLite3

struct RemoteTextInsert {
    var deviceID: String
    var seq: Int64
    var key: String
    var text: String
    var lastCopiedAtMs: Int64
    var firstCopiedAtMs: Int64
    var copyCount: Int
    var pinned: Bool
}

struct RemoteImageInsert {
    var deviceID: String
    var seq: Int64
    var key: String
    var sha: String
    var byteSize: Int
    var lastCopiedAtMs: Int64
    var firstCopiedAtMs: Int64
    var copyCount: Int
    var pinned: Bool
    var displayName: String?
    var localImagePath: String?
}

extension MacClipStore {
    func pruneImageCacheLocked(nowMs: Int64) {
        let storedPaths = queryStringsLocked(
            "SELECT local_image_path FROM clip_items WHERE local_image_path IS NOT NULL"
        )
        var storedByCanonical: [String: String] = [:]
        for path in storedPaths {
            storedByCanonical[Self.canonicalPath(path)] = path
        }
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: imageDirectory,
            includingPropertiesForKeys: keys
        ) else { return }
        var remaining: [(url: URL, canonical: String, modified: Date, size: Int)] = []
        var total = 0
        for file in files {
            let values = try? file.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { continue }
            let size = values?.fileSize ?? 0
            let modified = values?.contentModificationDate ?? Date.distantPast
            let canonical = Self.canonicalPath(file.path)
            if storedByCanonical[canonical] == nil {
                let oldEnough = nowMs - Int64(modified.timeIntervalSince1970 * 1000) > 5 * 60 * 1000
                if Self.isContentAddressedName(file.lastPathComponent) || oldEnough {
                    try? FileManager.default.removeItem(at: file)
                    continue
                }
            }
            remaining.append((file, canonical, modified, size))
            total += size
        }
        pruneThumbnailCacheLocked()
        guard total > ClipConstants.maxImageCacheBytes else { return }
        remaining.sort { $0.modified < $1.modified }
        var evicted = Set<String>()
        for entry in remaining {
            if total <= ClipConstants.maxImageCacheBytes { break }
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
            evicted.insert(storedByCanonical[entry.canonical] ?? entry.url.path)
        }
        guard !evicted.isEmpty else { return }
        for path in evicted {
            exec(
                "UPDATE clip_items SET local_image_path=NULL WHERE local_image_path=?",
                bindings: { stmt in self.bindText(stmt, 1, path) }
            )
        }
    }

    func pruneThumbnailCacheLocked() {
        let keys = Set(
            queryStringsLocked("SELECT dedupe_key FROM clip_items WHERE kind=\(ClipKind.image)")
                .compactMap { $0.hasPrefix("i:") ? String($0.dropFirst(2)) : nil }
        )
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: thumbnailDirectory,
            includingPropertiesForKeys: nil
        ) else { return }
        for file in files {
            let sha = file.deletingPathExtension().lastPathComponent
            if !keys.contains(sha) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    // MARK: - Row helpers

    func rowByIDLocked(_ id: Int64) -> MacClipRecord? {
        queryRowsLocked(
            "SELECT \(Self.columns) FROM clip_items WHERE id=? LIMIT 1",
            bindings: { stmt in sqlite3_bind_int64(stmt, 1, id) }
        ).first
    }

    func findRowLocked(device: String, dedupeKey: String) -> MacClipRecord? {
        queryRowsLocked(
            "SELECT \(Self.columns) FROM clip_items WHERE source_device_id=? AND dedupe_key=? ORDER BY last_copied_at_ms DESC, id DESC LIMIT 1",
            bindings: { stmt in
                self.bindText(stmt, 1, device)
                self.bindText(stmt, 2, dedupeKey)
            }
        ).first
    }

    func findRowLocked(device: String, remoteSeq: Int64) -> MacClipRecord? {
        queryRowsLocked(
            "SELECT \(Self.columns) FROM clip_items WHERE source_device_id=? AND remote_seq=? LIMIT 1",
            bindings: { stmt in
                self.bindText(stmt, 1, device)
                sqlite3_bind_int64(stmt, 2, remoteSeq)
            }
        ).first
    }

    @discardableResult
    func insertLocked(_ record: MacClipRecord, explicitID: Int64? = nil) -> MacClipRecord? {
        let sql = """
            INSERT INTO clip_items (
                \(explicitID != nil ? "id, " : "")seq, source_device_id, remote_seq, dedupe_key,
                kind, content_subtype, origin, first_copied_at_ms, last_copied_at_ms, copy_count,
                text_body, preview_text, mime_type, byte_size, file_name, display_name, width, height,
                source_app, is_sensitive, is_pinned, link_title, local_image_path
            ) VALUES (\(explicitID != nil ? "?, " : "")?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        let ok = prepareAndStep(sql) { stmt in
            var idx: Int32 = 1
            if let explicitID {
                sqlite3_bind_int64(stmt, idx, explicitID)
                idx += 1
            }
            sqlite3_bind_int64(stmt, idx, record.seq)
            self.bindText(stmt, idx + 1, record.sourceDeviceID)
            if let remoteSeq = record.remoteSeq {
                sqlite3_bind_int64(stmt, idx + 2, remoteSeq)
            } else {
                sqlite3_bind_null(stmt, idx + 2)
            }
            self.bindText(stmt, idx + 3, record.dedupeKey)
            sqlite3_bind_int64(stmt, idx + 4, Int64(record.kind))
            sqlite3_bind_int64(stmt, idx + 5, Int64(record.contentSubtype))
            sqlite3_bind_int64(stmt, idx + 6, Int64(record.origin))
            sqlite3_bind_int64(stmt, idx + 7, record.firstCopiedAtMs)
            sqlite3_bind_int64(stmt, idx + 8, record.lastCopiedAtMs)
            sqlite3_bind_int64(stmt, idx + 9, Int64(record.copyCount))
            self.bindText(stmt, idx + 10, record.textBody)
            self.bindText(stmt, idx + 11, record.previewText)
            self.bindText(stmt, idx + 12, record.mimeType)
            sqlite3_bind_int64(stmt, idx + 13, record.byteSize)
            self.bindText(stmt, idx + 14, record.fileName)
            self.bindText(stmt, idx + 15, record.displayName)
            sqlite3_bind_int64(stmt, idx + 16, Int64(record.width))
            sqlite3_bind_int64(stmt, idx + 17, Int64(record.height))
            self.bindText(stmt, idx + 18, record.sourceApp)
            sqlite3_bind_int(stmt, idx + 19, record.isSensitive ? 1 : 0)
            sqlite3_bind_int(stmt, idx + 20, record.isPinned ? 1 : 0)
            self.bindText(stmt, idx + 21, record.linkTitle)
            self.bindText(stmt, idx + 22, record.localImagePath)
        }
        guard ok else { return nil }
        let insertedID = sqlite3_last_insert_rowid(db)
        return rowByIDLocked(insertedID)
    }

    func updateLocked(_ record: MacClipRecord) -> MacClipRecord? {
        let ok = prepareAndStep("""
            UPDATE clip_items SET
                seq=?, source_device_id=?, remote_seq=?, dedupe_key=?, kind=?, content_subtype=?,
                origin=?, first_copied_at_ms=?, last_copied_at_ms=?, copy_count=?, text_body=?,
                preview_text=?, mime_type=?, byte_size=?, file_name=?, display_name=?, width=?,
                height=?, source_app=?, is_sensitive=?, is_pinned=?, link_title=?, local_image_path=?
            WHERE id=?
            """) { stmt in
            sqlite3_bind_int64(stmt, 1, record.seq)
            self.bindText(stmt, 2, record.sourceDeviceID)
            if let remoteSeq = record.remoteSeq {
                sqlite3_bind_int64(stmt, 3, remoteSeq)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            self.bindText(stmt, 4, record.dedupeKey)
            sqlite3_bind_int64(stmt, 5, Int64(record.kind))
            sqlite3_bind_int64(stmt, 6, Int64(record.contentSubtype))
            sqlite3_bind_int64(stmt, 7, Int64(record.origin))
            sqlite3_bind_int64(stmt, 8, record.firstCopiedAtMs)
            sqlite3_bind_int64(stmt, 9, record.lastCopiedAtMs)
            sqlite3_bind_int64(stmt, 10, Int64(record.copyCount))
            self.bindText(stmt, 11, record.textBody)
            self.bindText(stmt, 12, record.previewText)
            self.bindText(stmt, 13, record.mimeType)
            sqlite3_bind_int64(stmt, 14, record.byteSize)
            self.bindText(stmt, 15, record.fileName)
            self.bindText(stmt, 16, record.displayName)
            sqlite3_bind_int64(stmt, 17, Int64(record.width))
            sqlite3_bind_int64(stmt, 18, Int64(record.height))
            self.bindText(stmt, 19, record.sourceApp)
            sqlite3_bind_int(stmt, 20, record.isSensitive ? 1 : 0)
            sqlite3_bind_int(stmt, 21, record.isPinned ? 1 : 0)
            self.bindText(stmt, 22, record.linkTitle)
            self.bindText(stmt, 23, record.localImagePath)
            sqlite3_bind_int64(stmt, 24, record.id)
        }
        guard ok else { return nil }
        return rowByIDLocked(record.id)
    }

    func insertRemoteTextLocked(_ input: RemoteTextInsert) -> MacClipRecord? {
        let subtype = ClipTextClassifier.subtype(input.text)
        let kind = subtype == ClipSubtype.url ? ClipKind.link : ClipKind.text
        let sensitive = ClipTextClassifier.isSensitive(input.text, subtype: subtype)
        let record = MacClipRecord(
            id: 0,
            seq: input.seq,
            sourceDeviceID: input.deviceID,
            remoteSeq: input.seq,
            dedupeKey: input.key,
            kind: kind,
            contentSubtype: subtype,
            origin: ClipOrigin.phoneCopy,
            firstCopiedAtMs: input.firstCopiedAtMs,
            lastCopiedAtMs: input.lastCopiedAtMs,
            copyCount: input.copyCount,
            textBody: input.text,
            previewText: ClipTextClassifier.preview(input.text),
            mimeType: nil,
            byteSize: Int64(input.text.utf8.count),
            fileName: nil,
            displayName: nil,
            width: 0,
            height: 0,
            sourceApp: nil,
            isSensitive: sensitive,
            isPinned: input.pinned,
            linkTitle: nil,
            localImagePath: nil
        )
        return insertLocked(record)
    }

    func insertRemoteImageLocked(_ input: RemoteImageInsert) -> MacClipRecord? {
        let display = (input.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "Image"
        let cached = input.localImagePath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            ?? existingImageURLLocked(sha: input.sha)?.path
        let record = MacClipRecord(
            id: 0,
            seq: input.seq,
            sourceDeviceID: input.deviceID,
            remoteSeq: input.seq,
            dedupeKey: input.key,
            kind: ClipKind.image,
            contentSubtype: ClipSubtype.plain,
            origin: ClipOrigin.phoneCopy,
            firstCopiedAtMs: input.firstCopiedAtMs,
            lastCopiedAtMs: input.lastCopiedAtMs,
            copyCount: input.copyCount,
            textBody: nil,
            previewText: display,
            mimeType: nil,
            byteSize: Int64(input.byteSize),
            fileName: nil,
            displayName: display,
            width: 0,
            height: 0,
            sourceApp: nil,
            isSensitive: false,
            isPinned: input.pinned,
            linkTitle: nil,
            localImagePath: cached
        )
        return insertLocked(record)
    }

    func deleteRowLocked(_ id: Int64) {
        exec("DELETE FROM clip_items WHERE id=?", bindings: { stmt in sqlite3_bind_int64(stmt, 1, id) })
    }

    func updateCopiedTimeLocked(_ id: Int64, lastCopiedAtMs: Int64) {
        exec(
            "UPDATE clip_items SET last_copied_at_ms=? WHERE id=?",
            bindings: { stmt in
                sqlite3_bind_int64(stmt, 1, lastCopiedAtMs)
                sqlite3_bind_int64(stmt, 2, id)
            }
        )
    }

    func updateLocalImagePathLocked(_ id: Int64, path: String?) {
        exec(
            "UPDATE clip_items SET local_image_path=? WHERE id=?",
            bindings: { stmt in
                self.bindText(stmt, 1, path)
                sqlite3_bind_int64(stmt, 2, id)
            }
        )
    }

    func deleteRemoteRowsLocked(_ deviceID: String) {
        exec(
            "DELETE FROM clip_items WHERE source_device_id=? AND remote_seq IS NOT NULL",
            bindings: { stmt in self.bindText(stmt, 1, deviceID) }
        )
    }

    // MARK: - Cursors

    func loadCursorLocked(_ deviceID: String) -> ClipSyncCursor {
        var cursor = ClipSyncCursor(deviceID: deviceID)
        guard let stmt = prepare("SELECT contiguous_seq, seen_seqs, last_sync_at_ms FROM sync_cursors WHERE device_id=?") else {
            return cursor
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, deviceID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return cursor }
        cursor.contiguousSeq = sqlite3_column_int64(stmt, 0)
        let rawSeen = columnText(stmt, 1) ?? "[]"
        if let data = rawSeen.data(using: .utf8),
           let arr = try? JSONDecoder().decode([Int64].self, from: data) {
            cursor.seenSeqs = Set(arr)
        }
        cursor.lastSyncAtMs = sqlite3_column_int64(stmt, 2)
        return cursor
    }

}
