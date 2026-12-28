import CryptoKit
import Foundation
import SQLite3

extension MacClipStore {
    func open(inMemory: Bool) {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if !inMemory {
            try? FileManager.default.createDirectory(
                at: dbURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }
        let path = inMemory ? ":memory:" : dbURL.path
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else { return }
        exec("PRAGMA busy_timeout=2000")
        if !inMemory {
            exec("PRAGMA journal_mode=WAL")
            exec("PRAGMA synchronous=NORMAL")
        }
    }

    func createSchema() {
        exec("""
            CREATE TABLE IF NOT EXISTS clip_items (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                seq INTEGER NOT NULL DEFAULT 0,
                source_device_id TEXT NOT NULL DEFAULT 'mac',
                remote_seq INTEGER,
                dedupe_key TEXT NOT NULL,
                kind INTEGER NOT NULL,
                content_subtype INTEGER NOT NULL DEFAULT 0,
                origin INTEGER NOT NULL DEFAULT 0,
                first_copied_at_ms INTEGER NOT NULL,
                last_copied_at_ms INTEGER NOT NULL,
                copy_count INTEGER NOT NULL DEFAULT 1,
                text_body TEXT,
                preview_text TEXT,
                mime_type TEXT,
                byte_size INTEGER NOT NULL DEFAULT 0,
                file_name TEXT,
                display_name TEXT,
                width INTEGER NOT NULL DEFAULT 0,
                height INTEGER NOT NULL DEFAULT 0,
                source_app TEXT,
                is_sensitive INTEGER NOT NULL DEFAULT 0,
                is_pinned INTEGER NOT NULL DEFAULT 0,
                link_title TEXT,
                local_image_path TEXT
            )
            """)
        exec("""
            CREATE UNIQUE INDEX IF NOT EXISTS idx_clips_remote
            ON clip_items(source_device_id, remote_seq)
            WHERE remote_seq IS NOT NULL
            """)
        exec("CREATE INDEX IF NOT EXISTS idx_clips_dedupe ON clip_items(source_device_id, dedupe_key)")
        exec("CREATE INDEX IF NOT EXISTS idx_clips_last ON clip_items(last_copied_at_ms DESC)")
        exec("""
            CREATE TABLE IF NOT EXISTS sync_cursors (
                device_id TEXT PRIMARY KEY,
                contiguous_seq INTEGER NOT NULL DEFAULT 0,
                seen_seqs TEXT NOT NULL DEFAULT '[]',
                last_sync_at_ms INTEGER NOT NULL DEFAULT 0
            )
            """)
    }

    // MARK: - Retention / cursors

    static func clampRetention(_ value: Int) -> Int {
        min(ClipConstants.maxRetentionHours, max(ClipConstants.minRetentionHours, value))
    }

    var retentionHours: Int {
        lock.lock()
        defer { lock.unlock() }
        return retentionHoursValue
    }

    func setRetentionHours(_ value: Int) {
        lock.lock()
        retentionHoursValue = Self.clampRetention(value)
        pruneLocked(nowProvider())
        lock.unlock()
    }

    func cursor(deviceID: String) -> ClipSyncCursor {
        lock.lock()
        defer { lock.unlock() }
        return loadCursorLocked(deviceID)
    }

    func recordQuickSeq(deviceID: String, seq: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard seq > 0 else { return false }
        var cursor = loadCursorLocked(deviceID)
        if seq <= cursor.contiguousSeq { return false }
        if seq == cursor.contiguousSeq + 1 {
            cursor.contiguousSeq = seq
            while cursor.seenSeqs.contains(cursor.contiguousSeq + 1) {
                cursor.seenSeqs.remove(cursor.contiguousSeq + 1)
                cursor.contiguousSeq += 1
            }
            saveCursorLocked(cursor)
            return !cursor.seenSeqs.isEmpty
        }
        cursor.seenSeqs.insert(seq)
        saveCursorLocked(cursor)
        return true
    }

    func applyDeltaCursor(
        deviceID: String,
        seqs: [Int64],
        latestSeq: Int64,
        pageComplete: Bool,
        nowMs: Int64
    ) -> ClipCursorApplyResult {
        lock.lock()
        defer { lock.unlock() }
        var cursor = loadCursorLocked(deviceID)
        if cursor.contiguousSeq > 0 && latestSeq < cursor.contiguousSeq {
            deleteRemoteRowsLocked(deviceID)
            exec(
                "DELETE FROM sync_cursors WHERE device_id=?",
                bindings: { stmt in self.bindText(stmt, 1, deviceID) }
            )
            saveCursorLocked(ClipSyncCursor(deviceID: deviceID))
            return .reset
        }
        if pageComplete {
            cursor.contiguousSeq = max(cursor.contiguousSeq, latestSeq)
            cursor.seenSeqs.removeAll()
            cursor.lastSyncAtMs = nowMs
        } else {
            for seq in seqs where seq > cursor.contiguousSeq {
                cursor.seenSeqs.insert(seq)
            }
        }
        saveCursorLocked(cursor)
        return .applied(cursor)
    }

    // MARK: - Local rows

    @discardableResult
    func recordLocalText(_ raw: String, sourceApp: String? = nil) -> MacClipRecord? {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let clean = ClipTextClassifier.clampUTF8(trimmed, maxBytes: ClipConstants.maxItemBytes)
        let now = nowProvider()
        let key = "t:" + ClipTextClassifier.sha256Hex(clean)
        var firstAt = now
        var copyCount = 1
        var pinned = false
        if let existing = findRowLocked(device: ClipConstants.localDeviceID, dedupeKey: key) {
            if now - existing.lastCopiedAtMs <= ClipConstants.duplicateDebounceMs { return nil }
            firstAt = existing.firstCopiedAtMs
            copyCount = existing.copyCount + 1
            pinned = existing.isPinned
            deleteRowLocked(existing.id)
        }
        let subtype = ClipTextClassifier.subtype(clean)
        let kind = subtype == ClipSubtype.url ? ClipKind.link : ClipKind.text
        let sensitive = ClipTextClassifier.isSensitive(clean, subtype: subtype)
        let record = MacClipRecord(
            id: 0,
            seq: 0,
            sourceDeviceID: ClipConstants.localDeviceID,
            remoteSeq: nil,
            dedupeKey: key,
            kind: kind,
            contentSubtype: subtype,
            origin: ClipOrigin.phoneCopy,
            firstCopiedAtMs: firstAt,
            lastCopiedAtMs: now,
            copyCount: copyCount,
            textBody: clean,
            previewText: ClipTextClassifier.preview(clean),
            mimeType: nil,
            byteSize: Int64(clean.utf8.count),
            fileName: nil,
            displayName: nil,
            width: 0,
            height: 0,
            sourceApp: sourceApp,
            isSensitive: sensitive,
            isPinned: pinned,
            linkTitle: nil,
            localImagePath: nil
        )
        let saved = insertLocked(record)
        pruneLocked(now)
        return saved
    }

    @discardableResult
    func recordLocalImage(
        data: Data,
        sha: String,
        mimeType: String,
        displayName: String? = nil,
        sourceApp: String? = nil
    ) -> MacClipRecord? {
        lock.lock()
        defer { lock.unlock() }
        guard !data.isEmpty, ClipImagePath.isValidSHA(sha) else { return nil }
        guard let fileURL = writeCacheFileLocked(data: data, sha: sha, mimeType: mimeType) else { return nil }
        let now = nowProvider()
        let key = "i:" + sha
        var firstAt = now
        var copyCount = 1
        var pinned = false
        if let existing = findRowLocked(device: ClipConstants.localDeviceID, dedupeKey: key) {
            if now - existing.lastCopiedAtMs <= ClipConstants.duplicateDebounceMs {
                updateLocalImagePathLocked(existing.id, path: fileURL.path)
                return nil
            }
            firstAt = existing.firstCopiedAtMs
            copyCount = existing.copyCount + 1
            pinned = existing.isPinned
            deleteRowLocked(existing.id)
        }
        let display = (displayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "Image"
        let record = MacClipRecord(
            id: 0,
            seq: 0,
            sourceDeviceID: ClipConstants.localDeviceID,
            remoteSeq: nil,
            dedupeKey: key,
            kind: ClipKind.image,
            contentSubtype: ClipSubtype.plain,
            origin: ClipOrigin.phoneCopy,
            firstCopiedAtMs: firstAt,
            lastCopiedAtMs: now,
            copyCount: copyCount,
            textBody: nil,
            previewText: display,
            mimeType: mimeType,
            byteSize: Int64(data.count),
            fileName: fileURL.lastPathComponent,
            displayName: display,
            width: 0,
            height: 0,
            sourceApp: sourceApp,
            isSensitive: false,
            isPinned: pinned,
            linkTitle: nil,
            localImagePath: fileURL.path
        )
        let saved = insertLocked(record)
        pruneLocked(now)
        return saved
    }

    // MARK: - Remote rows

    func upsertRemoteQuickText(
        deviceID: String,
        seq: Int64,
        lastCopiedAtMs: Int64,
        text raw: String
    ) -> (record: MacClipRecord?, changed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, seq > 0 else { return (nil, false) }
        let clean = ClipTextClassifier.clampUTF8(trimmed, maxBytes: ClipConstants.maxItemBytes)
        let key = "t:" + ClipTextClassifier.sha256Hex(clean)
        let now = nowProvider()
        if let existing = findRowLocked(device: deviceID, dedupeKey: key) {
            if existing.remoteSeq == seq {
                if existing.lastCopiedAtMs != lastCopiedAtMs {
                    updateCopiedTimeLocked(existing.id, lastCopiedAtMs: lastCopiedAtMs)
                    if let refreshed = rowByIDLocked(existing.id) {
                        return (refreshed, true)
                    }
                }
                return (existing, false)
            }
            deleteRowLocked(existing.id)
            let replaced = insertRemoteTextLocked(RemoteTextInsert(
                deviceID: deviceID,
                seq: seq,
                key: key,
                text: clean,
                lastCopiedAtMs: lastCopiedAtMs,
                firstCopiedAtMs: existing.firstCopiedAtMs,
                copyCount: existing.copyCount + 1,
                pinned: existing.isPinned
            ))
            pruneLocked(now)
            return (replaced, true)
        }
        if let collision = findRowLocked(device: deviceID, remoteSeq: seq) {
            deleteRowLocked(collision.id)
        }
        let inserted = insertRemoteTextLocked(RemoteTextInsert(
            deviceID: deviceID,
            seq: seq,
            key: key,
            text: clean,
            lastCopiedAtMs: lastCopiedAtMs,
            firstCopiedAtMs: lastCopiedAtMs,
            copyCount: 1,
            pinned: false
        ))
        pruneLocked(now)
        return (inserted, true)
    }

}
