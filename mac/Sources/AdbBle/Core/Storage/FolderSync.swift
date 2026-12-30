import AppKit
import Foundation

/// Persisted rule for a Mac folder synced with an Android folder over the
/// headless WebDAV bridge. Stored in `Application Support/AdbBle/folder-sync.json`
/// so third-party sync apps never see marker files inside synced folders.
struct FolderSyncBatch: Equatable, Sendable {
    struct Item: Equatable, Identifiable, Sendable {
        let id: String
        let name: String
        let mode: FolderSyncRule.Mode
        var status: FolderSyncRule.Status
        var detail: String
    }

    var items: [Item]
    var isRunning: Bool

    var completedCount: Int {
        items.filter { $0.status == .synced || $0.status == .upToDate || $0.status == .error }.count
    }

    var errorCount: Int {
        items.filter { $0.status == .error }.count
    }

    var overallStatus: FolderSyncRule.Status {
        if isRunning { return .syncing }
        if errorCount > 0 { return .error }
        return .synced
    }

    var title: String {
        if items.count == 1, let only = items.first {
            if isRunning { return "Syncing \(only.name)" }
            return only.status == .error ? "\(only.name) failed" : only.name
        }
        if isRunning { return "Syncing \(min(completedCount + 1, items.count)) of \(items.count)" }
        if errorCount > 0 { return "\(completedCount - errorCount) of \(items.count) · \(errorCount) error" }
        return "Synced \(items.count) of \(items.count)"
    }
}

/// Thread-safe trailing byte buffer so large rclone output never grows unbounded in memory.
final class RollingOutputBuffer: @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private var data = Data()

    init(maxBytes: Int) {
        self.maxBytes = max(1, maxBytes)
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        data.append(chunk)
        if data.count > maxBytes {
            data.removeFirst(data.count - maxBytes)
        }
        lock.unlock()
    }

    func string() -> String {
        lock.lock()
        let copy = data
        lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }
}

struct FolderSyncOutcome: Sendable {
    enum FailureKind: Equatable, Sendable {
        case cancelled
        case missingBaseline
        case tooManyDeletes
        case locked
        case unreachable
        case other
    }

    struct Failure: Equatable, Sendable {
        let kind: FailureKind
        let message: String
        let retryable: Bool
    }

    let ok: Bool
    let status: FolderSyncRule.Status
    let detail: String
    let output: String
    let rule: FolderSyncRule?
    var retryable: Bool = false

    /// rclone exit code 5 is the documented temporary error that retries may fix.
    static func isRetryableRcloneExit(_ exitCode: Int32) -> Bool {
        exitCode == 5
    }

    static func classify(
        exitCode: Int32,
        output: String,
        rule: FolderSyncRule,
        dryRun: Bool,
        resync: Bool,
        cancelled: Bool = false
    ) -> Failure {
        if cancelled {
            return Failure(kind: .cancelled, message: "Stopped", retryable: false)
        }
        let lower = output.lowercased()
        if output.contains("cannot find prior Path") {
            let msg = dryRun && rule.mode == .bisync && !resync
                ? "No bisync baseline yet; re-run with --resync"
                : strippedLastLine(output, exitCode: exitCode)
            return Failure(kind: .missingBaseline, message: msg, retryable: false)
        }
        if lower.contains("too many deletes") {
            return Failure(
                kind: .tooManyDeletes,
                message: "Too many deletes; verify folder then run: adbble sync run \(rule.id) --resync",
                retryable: false
            )
        }
        if lower.contains("prior lock file found") || (lower.contains("bisync") && lower.contains("lock file")) {
            return Failure(
                kind: .locked,
                message: "Bisync locked by a prior run; wait or remove stale lock then retry",
                retryable: false
            )
        }
        let unreachableTokens = [
            "connection refused", "dial tcp", "i/o timeout",
            "no route to host", "network is unreachable",
            "context deadline exceeded"
        ]
        if unreachableTokens.contains(where: { lower.contains($0) }) ||
            (lower.contains("propfind") && lower.contains("timed out")) {
            return Failure(
                kind: .unreachable,
                message: "Phone file server unreachable — keep phone on this Wi-Fi",
                retryable: true
            )
        }
        return Failure(
            kind: .other,
            message: strippedLastLine(output, exitCode: exitCode),
            retryable: isRetryableRcloneExit(exitCode)
        )
    }

    private static func strippedLastLine(_ output: String, exitCode: Int32) -> String {
        let rawError = output
            .split(separator: "\n")
            .map(String.init)
            .last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
            ?? "rclone exited with code \(exitCode)"
        return rawError.replacingOccurrences(
            of: #"^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} [A-Z]+\s*:\s*"#,
            with: "",
            options: .regularExpression
        )
    }
}

struct FolderSyncRule: Codable, Equatable, Identifiable, Sendable {
    enum Mode: String, Codable, CaseIterable, Sendable {
        case copy
        case pull
        case bisync

        var symbolName: String {
            switch self {
            case .bisync: return "arrow.left.arrow.right"
            case .pull: return "arrow.left"
            case .copy: return "arrow.right"
            }
        }
    }

    enum Status: String, Codable, Sendable {
        case synced
        case upToDate = "up_to_date"
        case waitingPhone = "waiting_phone"
        case syncing
        case paused
        case error

        var nsColor: NSColor {
            switch self {
            case .synced, .upToDate: return NSColor(srgbRed: 0.24, green: 0.72, blue: 0.42, alpha: 1)
            case .syncing: return NSColor(srgbRed: 0.22, green: 0.52, blue: 0.94, alpha: 1)
            case .waitingPhone, .paused: return NSColor(srgbRed: 0.90, green: 0.66, blue: 0.16, alpha: 1)
            case .error: return NSColor(srgbRed: 0.88, green: 0.30, blue: 0.30, alpha: 1)
            }
        }
    }

    var id: String
    var macPath: String
    var phonePath: String
    var mode: Mode
    /// 0 = every BLE connect; positive = on connect when due + scheduled wakeup while connected.
    var intervalMinutes: Int
    var paused: Bool
    var readOnly: Bool
    var applyVisuals: Bool
    var lastRunAt: Date?
    var lastStatus: Status
    var lastDetail: String?
    var lastFileCount: Int?
    var lastBytes: Int64?

    var displayName: String {
        URL(fileURLWithPath: macPath).lastPathComponent
    }

    var shouldRunOnConnect: Bool {
        !paused && (intervalMinutes == 0 || isDueByTime)
    }

    var isDueByTime: Bool {
        guard !paused, intervalMinutes > 0 else { return false }
        guard let lastRunAt else { return true }
        return Date().timeIntervalSince(lastRunAt) >= TimeInterval(intervalMinutes * 60)
    }

    var nextRunAt: Date? {
        guard !paused, intervalMinutes > 0 else { return nil }
        let base = lastRunAt ?? Date()
        return base.addingTimeInterval(TimeInterval(intervalMinutes * 60))
    }

    static func nextDueDate(for rules: [FolderSyncRule]) -> Date? {
        rules.compactMap(\.nextRunAt).min()
    }

    static func slug(from path: String) -> String {
        let base = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        let cleaned = base
            .map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let collapsed = String(cleaned)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? "folder" : collapsed
    }

    static func uniqueSlug(from path: String, existingIds: Set<String>) -> String {
        let base = slug(from: path)
        if !existingIds.contains(base) { return base }
        var index = 2
        while existingIds.contains("\(base)-\(index)") {
            index += 1
        }
        return "\(base)-\(index)"
    }

    func effectiveStatus(isSyncing: Bool) -> Status {
        if isSyncing { return .syncing }
        if paused { return .paused }
        return lastStatus
    }

    static func parseInterval(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "0" || trimmed == "manual" || trimmed == "off" { return 0 }
        if trimmed.hasSuffix("d"), let days = Int(trimmed.dropLast()), days >= 0 {
            return days * 24 * 60
        }
        if trimmed.hasSuffix("h"), let hours = Int(trimmed.dropLast()), hours >= 0 {
            return hours * 60
        }
        if trimmed.hasSuffix("m"), let mins = Int(trimmed.dropLast()), mins >= 0 {
            return mins
        }
        if let mins = Int(trimmed), mins >= 0 {
            return mins
        }
        return nil
    }

    static func formatInterval(_ minutes: Int) -> String {
        if minutes <= 0 { return "manual" }
        if minutes % (24 * 60) == 0 { return "\(minutes / (24 * 60))d" }
        if minutes % 60 == 0 { return "\(minutes / 60)h" }
        return "\(minutes)m"
    }

    var triggerLabel: String {
        if intervalMinutes > 0 { return "Every \(Self.formatInterval(intervalMinutes))" }
        return "On connect"
    }

    var triggerDescription: String {
        if intervalMinutes > 0 {
            return "Syncs on connect when due and every \(Self.formatInterval(intervalMinutes)) while connected"
        }
        return "Syncs on every BLE connect"
    }

    static func normalizedPhonePath(_ raw: String) -> String {
        raw.hasPrefix("/") ? raw : "/\(raw)"
    }

    /// Pure rclone argument builder shared by execution and tests.
    /// Bounds HTTP retries/timeouts so `AppModel` owns the single retry decision
    /// instead of rclone looping for minutes against an unreachable phone server.
    func rcloneArguments(url: String, dryRun: Bool, resync: Bool) -> [String]? {
        let remoteSpec = ":webdav:\(Self.normalizedPhonePath(phonePath))"
        var args: [String] = []
        switch mode {
        case .bisync where !readOnly:
            args.append(contentsOf: ["bisync", macPath, remoteSpec])
            if resync { args.append("--resync") }
            // rclone default: tolerates normal app/browser chunk rotation while blocking >50% wipes.
            args.append(contentsOf: ["--max-delete", "50"])
        case .pull:
            if readOnly { return nil }
            args.append(contentsOf: ["copy", remoteSpec, macPath])
        case .copy, .bisync:
            args.append(contentsOf: ["copy", macPath, remoteSpec])
        }
        args.append(contentsOf: [
            "--config", "/dev/null",
            "--webdav-url", url,
            "--webdav-vendor", "other",
            "--transfers", "4",
            "--checkers", "4",
            "--retries", "1",
            "--low-level-retries", "2",
            "--contimeout", "10s",
            "--timeout", "30s",
            "--size-only",
            "--exclude", ".DS_Store",
            "--exclude", "._*",
            "--exclude", "Icon\r",
            "--exclude", "Icon\u{240D}",
            "--exclude", ".git/**",
            "--stats", "0",
            "--log-level", "NOTICE"
        ])
        if dryRun { args.append("--dry-run") }
        return args
    }
}

enum FolderSyncStore {
    static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AdbBle", isDirectory: true)
            .appendingPathComponent("folder-sync.json")
    }

    static func load(from url: URL = fileURL) -> [FolderSyncRule] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([FolderSyncRule].self, from: data)) ?? []
    }

    static func save(_ rules: [FolderSyncRule], to url: URL = fileURL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(rules) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// Native Finder visuals: colored `Android Sync` Finder Tag (sidebar filter,
/// zero extra files inside the folder) + optional tinted folder icon with an
/// SF Symbol glyph via `NSWorkspace.setIcon` (rclone excludes `Icon\r`).
enum FolderSyncVisuals {
    static let tagName = "Android Sync"
    // Keep the global Finder "Android Sync" tag permanently Green (2);
    // the folder icon badge carries per-state status color.
    private static let tagColorCode = 2
    private static let tagXattr = "com.apple.metadata:_kMDItemUserTags"

    private static func symbolName(for status: FolderSyncRule.Status) -> String {
        switch status {
        case .synced, .upToDate: return "arrow.triangle.2.circlepath"
        case .syncing: return "arrow.triangle.2.circlepath.circle.fill"
        case .waitingPhone: return "iphone.slash"
        case .paused: return "pause.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    static func apply(to path: String, status: FolderSyncRule.Status, includeIcon: Bool) {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { return }
        applyFinderTag(to: path, status: status)
        if includeIcon {
            let image = renderFolderIcon(status: status)
            NSWorkspace.shared.setIcon(image, forFile: url.path, options: [])
        }
    }

    static func remove(from path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        let existing = readFinderTags(at: path)
        let filtered = existing.filter { !$0.hasPrefix("\(tagName)\n") && $0 != tagName }
        if filtered.isEmpty {
            removexattr(path, tagXattr, 0)
        } else {
            writeFinderTags(filtered, to: path)
        }
        NSWorkspace.shared.setIcon(nil, forFile: path, options: [])
    }

    static func applyFinderTag(to path: String, status: FolderSyncRule.Status) {
        var tags = readFinderTags(at: path).filter { !$0.hasPrefix("\(tagName)\n") && $0 != tagName }
        tags.append("\(tagName)\n\(tagColorCode)")
        writeFinderTags(tags, to: path)
    }

    private static func readFinderTags(at path: String) -> [String] {
        let size = getxattr(path, tagXattr, nil, 0, 0, 0)
        guard size > 0 else { return [] }
        var buf = Data(count: size)
        let read = buf.withUnsafeMutableBytes { raw in
            getxattr(path, tagXattr, raw.baseAddress, size, 0, 0)
        }
        guard read > 0,
              let arr = try? PropertyListSerialization.propertyList(from: buf.prefix(read), format: nil) as? [String] else {
            return []
        }
        return arr
    }

    private static func writeFinderTags(_ tags: [String], to path: String) {
        guard let plist = try? PropertyListSerialization.data(fromPropertyList: tags, format: .binary, options: 0) else {
            return
        }
        plist.withUnsafeBytes { raw in
            _ = setxattr(path, tagXattr, raw.baseAddress, raw.count, 0, 0)
        }
    }

    /// Draws a macOS-style tinted folder with a crisp white phone/sync badge —
    /// matches the macOS Customize Folder aesthetic with zero external assets.
    static func renderFolderIcon(status: FolderSyncRule.Status, side: CGFloat = 256) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        defer { image.unlockFocus() }

        let base = NSWorkspace.shared.icon(for: .folder)
        let rect = NSRect(x: 0, y: 0, width: side, height: side)
        base.draw(in: rect)

        // Subtle status tint masked to the folder silhouette.
        let tint = status.nsColor
        NSGraphicsContext.current?.cgContext.saveGState()
        if let cgImage = base.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            NSGraphicsContext.current?.cgContext.clip(to: rect, mask: cgImage)
            tint.withAlphaComponent(0.32).setFill()
            rect.fill(using: .sourceAtop)
        }
        NSGraphicsContext.current?.cgContext.restoreGState()

        // Engraved center glyph on the folder front face.
        let badgeSize = side * 0.30
        let badgeRect = NSRect(
            x: (side - badgeSize) / 2,
            y: side * 0.28,
            width: badgeSize,
            height: badgeSize
        )
        let cfg = NSImage.SymbolConfiguration(pointSize: badgeSize * 0.78, weight: .semibold)
        if let sym = NSImage(systemSymbolName: symbolName(for: status), accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) {
            let tinted = NSImage(size: sym.size)
            tinted.lockFocus()
            NSColor.white.withAlphaComponent(0.92).set()
            let drawRect = NSRect(origin: .zero, size: sym.size)
            sym.draw(in: drawRect)
            drawRect.fill(using: .sourceAtop)
            tinted.unlockFocus()
            let x = badgeRect.midX - sym.size.width / 2
            let y = badgeRect.midY - sym.size.height / 2
            // Soft drop shadow for legibility on lighter tints.
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            shadow.shadowBlurRadius = side * 0.025
            shadow.shadowOffset = NSSize(width: 0, height: -side * 0.01)
            NSGraphicsContext.current?.saveGraphicsState()
            shadow.set()
            tinted.draw(at: NSPoint(x: x, y: y), from: .zero, operation: .sourceOver, fraction: 1.0)
            NSGraphicsContext.current?.restoreGraphicsState()
        }

        return image
    }

    /// Detects cloud-only (evicted) iCloud files inside `path` so sync never
    /// mistakes an un-downloaded placeholder for a deleted file.
    static func countEvictedCloudFiles(at path: String, limit: Int = 2000) -> Int {
        let root = URL(fileURLWithPath: path)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .ubiquitousItemDownloadingStatusKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var evicted = 0
        var seen = 0
        for case let url as URL in enumerator {
            seen += 1
            if seen > limit { break }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .ubiquitousItemDownloadingStatusKey]),
                  values.isRegularFile == true,
                  let status = values.ubiquitousItemDownloadingStatus,
                  status == .notDownloaded else { continue }
            evicted += 1
        }
        return evicted
    }

    static func countLocalFiles(at path: String) -> (count: Int, bytes: Int64) {
        let root = URL(fileURLWithPath: path)
        // Do not skip hidden files: rclone only excludes .DS_Store, ._*, and Icon\r.
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else { return (0, 0) }
        var count = 0
        var bytes: Int64 = 0
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if name == ".DS_Store" || name.hasPrefix("._") || name == "Icon\r" { continue }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            count += 1
            bytes += Int64(values.fileSize ?? 0)
        }
        return (count, bytes)
    }
}
