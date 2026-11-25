import AppKit
import Foundation
import OSLog

/// One timestamped line in the in-app log.
struct LogEntry: Identifiable, Sendable {
    let id = UUID()
    let time: Date
    let text: String

    /// `12:03:44`, stable formatter shared by every entry.
    var timeText: String {
        Self.timeFormatter.string(from: time)
    }

    static func parse(line: String) -> LogEntry? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("["), let closing = trimmed.firstIndex(of: "]") {
            let timeStr = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closing])
            let message = String(trimmed[trimmed.index(after: closing)...]).trimmingCharacters(in: .whitespaces)
            let date = dateTimeFormatter.date(from: timeStr) ?? timeFormatter.date(from: timeStr) ?? Date()
            return LogEntry(time: date, text: message)
        }
        return LogEntry(time: Date(), text: trimmed)
    }

    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static let dateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}

/// Thread-safe, debounced persistent log writer for `~/Library/Logs/AdbBle/app.log`.
final class PersistentLogStore: @unchecked Sendable {
    static let shared = PersistentLogStore()

    private let logger = Logger(subsystem: "in.sj010.adbble", category: "App")
    private let fileURL: URL
    private let queue = DispatchQueue(label: "in.sj010.adbble.logstore", qos: .utility)
    private var pendingLines: [String] = []
    private var flushWorkItem: DispatchWorkItem?

    private static let maxFileSizeBytes: Int64 = 100 * 1024 // 100 KB cap

    init() {
        let logsDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/AdbBle", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        self.fileURL = logsDir.appendingPathComponent("app.log")

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.flushSync()
        }
    }

    /// Read historical entries on app launch.
    func loadRecentEntries(limit: Int = 50) -> [LogEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return []
        }
        let lines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
        let slice = lines.suffix(limit)
        return slice.compactMap { LogEntry.parse(line: $0) }
    }

    /// Record a log entry (writes to OSLog + schedules debounced disk append).
    func log(_ text: String, time: Date = Date()) {
        logger.info("\(text, privacy: .public)")

        let line = "[\(LogEntry.dateTimeFormatter.string(from: time))] \(text)\n"
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingLines.append(line)

            if self.pendingLines.count >= 20 {
                self.flushInternal()
            } else if self.flushWorkItem == nil {
                let item = DispatchWorkItem { [weak self] in
                    self?.flushInternal()
                }
                self.flushWorkItem = item
                self.queue.asyncAfter(deadline: .now() + 2.0, execute: item)
            }
        }
    }

    /// Clear file on disk.
    func clear() {
        queue.async { [weak self] in
            guard let self else { return }
            self.flushWorkItem?.cancel()
            self.flushWorkItem = nil
            self.pendingLines.removeAll()
            try? Data().write(to: self.fileURL)
        }
    }

    private func flushSync() {
        queue.sync {
            self.flushWorkItem?.cancel()
            self.flushWorkItem = nil
            self.flushInternal()
        }
    }

    private func flushInternal() {
        flushWorkItem = nil
        guard !pendingLines.isEmpty else { return }

        let chunk = pendingLines.joined()
        pendingLines.removeAll()

        guard let data = chunk.data(using: .utf8) else { return }

        rotateIfNeeded()

        if let handle = try? FileHandle(forWritingTo: fileURL) {
            _ = try? handle.seekToEnd()
            _ = try? handle.write(contentsOf: data)
            _ = try? handle.close()
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private func rotateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? Int64,
              size > Self.maxFileSizeBytes,
              let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return
        }
        let lines = content.components(separatedBy: .newlines)
        let trimmedLines = lines.suffix(lines.count / 2)
        let trimmedContent = trimmedLines.joined(separator: "\n")
        try? trimmedContent.write(to: fileURL, atomically: true, encoding: .utf8)
    }
}
