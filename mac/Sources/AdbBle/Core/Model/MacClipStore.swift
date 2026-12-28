import CryptoKit
import Foundation
import SQLite3

final class MacClipStore {
    let dbURL: URL
    let imageDirectory: URL
    let thumbnailDirectory: URL
    var nowProvider: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }

    var db: OpaquePointer?
    let lock = NSLock()
    var retentionHoursValue = ClipConstants.defaultRetentionHours
    let cleanupDirectory: URL?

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

    static let columns = """
        id, seq, source_device_id, remote_seq, dedupe_key, kind, content_subtype, origin,
        first_copied_at_ms, last_copied_at_ms, copy_count, text_body, preview_text, mime_type,
        byte_size, file_name, display_name, width, height, source_app, is_sensitive, is_pinned,
        link_title, local_image_path
        """

}
