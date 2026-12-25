import CryptoKit
import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum ClipCursorApplyResult: Equatable {
    case applied(ClipSyncCursor)
    case reset
}

/// SQLite-backed unified clipboard store on the Mac, mirroring Android's
/// retention/row/image caps plus per-device delta cursors and a content-addressed
/// image cache.
final class MacClipStore {
    let dbURL: URL
    let imageDirectory: URL
    let thumbnailDirectory: URL
    var nowProvider: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }

    private var db: OpaquePointer?
    private let lock = NSLock()
    private var retentionHoursValue = ClipConstants.defaultRetentionHours
    private let cleanupDirectory: URL?

    init(
        directory: URL? = nil,
        inMemory: Bool = false,
        retentionHours: Int = ClipConstants.defaultRetentionHours
    ) {
        let resolvedDir: URL
        if let directory {
            resolvedDir = directory
            cleanupDirectory = nil
        } else if inMemory {
            resolvedDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("adbble-clip-\(UUID().uuidString)", isDirectory: true)
            cleanupDirectory = resolvedDir
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            resolvedDir = support.appendingPathComponent("AdbBle", isDirectory: true)
            cleanupDirectory = nil
        }
        imageDirectory = resolvedDir.appendingPathComponent("ClipImages", isDirectory: true)
        thumbnailDirectory = resolvedDir.appendingPathComponent("ClipThumbs", isDirectory: true)
        dbURL = resolvedDir.appendingPathComponent("clipboard.sqlite3")
        try? FileManager.default.createDirectory(at: imageDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: thumbnailDirectory, withIntermediateDirectories: true)
        retentionHoursValue = Self.clampRetention(retentionHours)
        open(inMemory: inMemory)
        createSchema()
    }

    deinit {
        if let db { sqlite3_close(db) }
        if let cleanupDirectory {
            try? FileManager.default.removeItem(at: cleanupDirectory)
        }
    }

    // MARK: - Setup

    private func open(inMemory: Bool) {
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

    private func createSchema() {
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
            let replaced = insertRemoteTextLocked(
                deviceID: deviceID,
                seq: seq,
                key: key,
                text: clean,
                lastCopiedAtMs: lastCopiedAtMs,
                firstCopiedAtMs: existing.firstCopiedAtMs,
                copyCount: existing.copyCount + 1,
                pinned: existing.isPinned
            )
            pruneLocked(now)
            return (replaced, true)
        }
        if let collision = findRowLocked(device: deviceID, remoteSeq: seq) {
            deleteRowLocked(collision.id)
        }
        let inserted = insertRemoteTextLocked(
            deviceID: deviceID,
            seq: seq,
            key: key,
            text: clean,
            lastCopiedAtMs: lastCopiedAtMs,
            firstCopiedAtMs: lastCopiedAtMs,
            copyCount: 1,
            pinned: false
        )
        pruneLocked(now)
        return (inserted, true)
    }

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
            let replaced = insertRemoteImageLocked(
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
            )
            pruneLocked(now)
            return (replaced, true)
        }
        if let collision = findRowLocked(device: deviceID, remoteSeq: seq) {
            deleteRowLocked(collision.id)
        }
        let cached = existingImageURLLocked(sha: sha)?.path
        let inserted = insertRemoteImageLocked(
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
        )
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

    private func upsertRemoteWireItemLocked(deviceID: String, item: ClipWireItem) -> MacClipRecord? {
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

    private func existingImageURLLocked(sha: String) -> URL? {
        guard ClipImagePath.isValidSHA(sha) else { return nil }
        for ext in ["png", "jpg", "webp"] {
            let url = imageDirectory.appendingPathComponent("\(sha).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    private func writeCacheFileLocked(data: Data, sha: String, mimeType: String) -> URL? {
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

    private static func isContentAddressedName(_ name: String) -> Bool {
        let chars = Array(name)
        guard chars.count >= 66 else { return false }
        let hex = chars.prefix(64).allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }
        return hex && chars[64] == "."
    }

    // MARK: - Prune

    private func pruneLocked(_ nowMs: Int64) {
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

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private func pruneImageCacheLocked(nowMs: Int64) {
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

    private func pruneThumbnailCacheLocked() {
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

    private static let columns = """
        id, seq, source_device_id, remote_seq, dedupe_key, kind, content_subtype, origin,
        first_copied_at_ms, last_copied_at_ms, copy_count, text_body, preview_text, mime_type,
        byte_size, file_name, display_name, width, height, source_app, is_sensitive, is_pinned,
        link_title, local_image_path
        """

    private func rowByIDLocked(_ id: Int64) -> MacClipRecord? {
        queryRowsLocked(
            "SELECT \(Self.columns) FROM clip_items WHERE id=? LIMIT 1",
            bindings: { stmt in sqlite3_bind_int64(stmt, 1, id) }
        ).first
    }

    private func findRowLocked(device: String, dedupeKey: String) -> MacClipRecord? {
        queryRowsLocked(
            "SELECT \(Self.columns) FROM clip_items WHERE source_device_id=? AND dedupe_key=? ORDER BY last_copied_at_ms DESC, id DESC LIMIT 1",
            bindings: { stmt in
                self.bindText(stmt, 1, device)
                self.bindText(stmt, 2, dedupeKey)
            }
        ).first
    }

    private func findRowLocked(device: String, remoteSeq: Int64) -> MacClipRecord? {
        queryRowsLocked(
            "SELECT \(Self.columns) FROM clip_items WHERE source_device_id=? AND remote_seq=? LIMIT 1",
            bindings: { stmt in
                self.bindText(stmt, 1, device)
                sqlite3_bind_int64(stmt, 2, remoteSeq)
            }
        ).first
    }

    @discardableResult
    private func insertLocked(_ record: MacClipRecord, explicitID: Int64? = nil) -> MacClipRecord? {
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

    private func updateLocked(_ record: MacClipRecord) -> MacClipRecord? {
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

    private func insertRemoteTextLocked(
        deviceID: String,
        seq: Int64,
        key: String,
        text: String,
        lastCopiedAtMs: Int64,
        firstCopiedAtMs: Int64,
        copyCount: Int,
        pinned: Bool
    ) -> MacClipRecord? {
        let subtype = ClipTextClassifier.subtype(text)
        let kind = subtype == ClipSubtype.url ? ClipKind.link : ClipKind.text
        let sensitive = ClipTextClassifier.isSensitive(text, subtype: subtype)
        let record = MacClipRecord(
            id: 0,
            seq: seq,
            sourceDeviceID: deviceID,
            remoteSeq: seq,
            dedupeKey: key,
            kind: kind,
            contentSubtype: subtype,
            origin: ClipOrigin.phoneCopy,
            firstCopiedAtMs: firstCopiedAtMs,
            lastCopiedAtMs: lastCopiedAtMs,
            copyCount: copyCount,
            textBody: text,
            previewText: ClipTextClassifier.preview(text),
            mimeType: nil,
            byteSize: Int64(text.utf8.count),
            fileName: nil,
            displayName: nil,
            width: 0,
            height: 0,
            sourceApp: nil,
            isSensitive: sensitive,
            isPinned: pinned,
            linkTitle: nil,
            localImagePath: nil
        )
        return insertLocked(record)
    }

    private func insertRemoteImageLocked(
        deviceID: String,
        seq: Int64,
        key: String,
        sha: String,
        byteSize: Int,
        lastCopiedAtMs: Int64,
        firstCopiedAtMs: Int64,
        copyCount: Int,
        pinned: Bool,
        displayName: String?,
        localImagePath: String?
    ) -> MacClipRecord? {
        let display = (displayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "Image"
        let cached = localImagePath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            ?? existingImageURLLocked(sha: sha)?.path
        let record = MacClipRecord(
            id: 0,
            seq: seq,
            sourceDeviceID: deviceID,
            remoteSeq: seq,
            dedupeKey: key,
            kind: ClipKind.image,
            contentSubtype: ClipSubtype.plain,
            origin: ClipOrigin.phoneCopy,
            firstCopiedAtMs: firstCopiedAtMs,
            lastCopiedAtMs: lastCopiedAtMs,
            copyCount: copyCount,
            textBody: nil,
            previewText: display,
            mimeType: nil,
            byteSize: Int64(byteSize),
            fileName: nil,
            displayName: display,
            width: 0,
            height: 0,
            sourceApp: nil,
            isSensitive: false,
            isPinned: pinned,
            linkTitle: nil,
            localImagePath: cached
        )
        return insertLocked(record)
    }

    private func deleteRowLocked(_ id: Int64) {
        exec("DELETE FROM clip_items WHERE id=?", bindings: { stmt in sqlite3_bind_int64(stmt, 1, id) })
    }

    private func updateCopiedTimeLocked(_ id: Int64, lastCopiedAtMs: Int64) {
        exec(
            "UPDATE clip_items SET last_copied_at_ms=? WHERE id=?",
            bindings: { stmt in
                sqlite3_bind_int64(stmt, 1, lastCopiedAtMs)
                sqlite3_bind_int64(stmt, 2, id)
            }
        )
    }

    private func updateLocalImagePathLocked(_ id: Int64, path: String?) {
        exec(
            "UPDATE clip_items SET local_image_path=? WHERE id=?",
            bindings: { stmt in
                self.bindText(stmt, 1, path)
                sqlite3_bind_int64(stmt, 2, id)
            }
        )
    }

    private func deleteRemoteRowsLocked(_ deviceID: String) {
        exec(
            "DELETE FROM clip_items WHERE source_device_id=? AND remote_seq IS NOT NULL",
            bindings: { stmt in self.bindText(stmt, 1, deviceID) }
        )
    }

    // MARK: - Cursors

    private func loadCursorLocked(_ deviceID: String) -> ClipSyncCursor {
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

    private func saveCursorLocked(_ cursor: ClipSyncCursor) {
        let seen = (try? JSONEncoder().encode(cursor.seenSeqs.sorted())) ?? Data("[]".utf8)
        let seenString = String(decoding: seen, as: UTF8.self)
        exec(
            """
            INSERT INTO sync_cursors (device_id, contiguous_seq, seen_seqs, last_sync_at_ms)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(device_id) DO UPDATE SET
                contiguous_seq=excluded.contiguous_seq,
                seen_seqs=excluded.seen_seqs,
                last_sync_at_ms=excluded.last_sync_at_ms
            """,
            bindings: { stmt in
                self.bindText(stmt, 1, cursor.deviceID)
                sqlite3_bind_int64(stmt, 2, cursor.contiguousSeq)
                self.bindText(stmt, 3, seenString)
                sqlite3_bind_int64(stmt, 4, cursor.lastSyncAtMs)
            }
        )
    }

    // MARK: - SQLite helpers

    private func exec(_ sql: String, bindings: ((OpaquePointer?) -> Void)? = nil) {
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        bindings?(stmt)
        sqlite3_step(stmt)
    }

    private func prepareAndStep(_ sql: String, bindings: (OpaquePointer?) -> Void) -> Bool {
        guard let stmt = prepare(sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        bindings(stmt)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func prepare(_ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        return stmt
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }

    private func queryRowsLocked(
        _ sql: String,
        bindings: ((OpaquePointer?) -> Void)?
    ) -> [MacClipRecord] {
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindings?(stmt)
        var rows: [MacClipRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(readRow(stmt))
        }
        return rows
    }

    private func queryStringsLocked(_ sql: String) -> [String] {
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let value = columnText(stmt, 0) { out.append(value) }
        }
        return out
    }

    private func readRow(_ stmt: OpaquePointer?) -> MacClipRecord {
        let remoteSeq: Int64? = sqlite3_column_type(stmt, 3) == SQLITE_NULL
            ? nil
            : sqlite3_column_int64(stmt, 3)
        return MacClipRecord(
            id: sqlite3_column_int64(stmt, 0),
            seq: sqlite3_column_int64(stmt, 1),
            sourceDeviceID: columnText(stmt, 2) ?? ClipConstants.localDeviceID,
            remoteSeq: remoteSeq,
            dedupeKey: columnText(stmt, 4) ?? "",
            kind: Int(sqlite3_column_int64(stmt, 5)),
            contentSubtype: Int(sqlite3_column_int64(stmt, 6)),
            origin: Int(sqlite3_column_int64(stmt, 7)),
            firstCopiedAtMs: sqlite3_column_int64(stmt, 8),
            lastCopiedAtMs: sqlite3_column_int64(stmt, 9),
            copyCount: Int(sqlite3_column_int64(stmt, 10)),
            textBody: columnText(stmt, 11),
            previewText: columnText(stmt, 12),
            mimeType: columnText(stmt, 13),
            byteSize: sqlite3_column_int64(stmt, 14),
            fileName: columnText(stmt, 15),
            displayName: columnText(stmt, 16),
            width: Int(sqlite3_column_int64(stmt, 17)),
            height: Int(sqlite3_column_int64(stmt, 18)),
            sourceApp: columnText(stmt, 19),
            isSensitive: sqlite3_column_int(stmt, 20) != 0,
            isPinned: sqlite3_column_int(stmt, 21) != 0,
            linkTitle: columnText(stmt, 22),
            localImagePath: columnText(stmt, 23)
        )
    }
}
