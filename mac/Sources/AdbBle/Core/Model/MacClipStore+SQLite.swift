import CryptoKit
import Foundation
import SQLite3

extension MacClipStore {
    func saveCursorLocked(_ cursor: ClipSyncCursor) {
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

    func exec(_ sql: String, bindings: ((OpaquePointer?) -> Void)? = nil) {
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        bindings?(stmt)
        sqlite3_step(stmt)
    }

    func prepareAndStep(_ sql: String, bindings: (OpaquePointer?) -> Void) -> Bool {
        guard let stmt = prepare(sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        bindings(stmt)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    func prepare(_ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        return stmt
    }

    func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }

    func queryRowsLocked(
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

    func queryStringsLocked(_ sql: String) -> [String] {
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let value = columnText(stmt, 0) { out.append(value) }
        }
        return out
    }

    func readRow(_ stmt: OpaquePointer?) -> MacClipRecord {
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
