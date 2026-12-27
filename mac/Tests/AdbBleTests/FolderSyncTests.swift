import Foundation
import Testing
@testable import AdbBle

@Suite("FolderSyncTests")
struct FolderSyncTests {
    @Test("slug normalizes spaces and punctuation")
    func slugNormalization() {
        #expect(FolderSyncRule.slug(from: "/tmp/iCloud/Notes Sync") == "notes-sync")
        #expect(FolderSyncRule.slug(from: "/tmp/My_Docs (2026)") == "my-docs-2026")
        #expect(FolderSyncRule.uniqueSlug(from: "/tmp/Docs", existingIds: ["docs"]) == "docs-2")
        #expect(FolderSyncRule.uniqueSlug(from: "/tmp/Docs", existingIds: ["docs", "docs-2"]) == "docs-3")
        #expect(FolderSyncRule.uniqueSlug(from: "/tmp/Notes", existingIds: ["docs"]) == "notes")
    }

    @Test("interval parses and formats cleanly")
    func intervalRoundTrip() {
        #expect(FolderSyncRule.parseInterval("3d") == 4320)
        #expect(FolderSyncRule.parseInterval("3h") == 180)
        #expect(FolderSyncRule.parseInterval("45m") == 45)
        #expect(FolderSyncRule.parseInterval("0") == 0)
        #expect(FolderSyncRule.parseInterval("manual") == 0)
        #expect(FolderSyncRule.parseInterval("abc") == nil)
        #expect(FolderSyncRule.formatInterval(4320) == "3d")
        #expect(FolderSyncRule.formatInterval(180) == "3h")
        #expect(FolderSyncRule.formatInterval(45) == "45m")
        #expect(FolderSyncRule.formatInterval(0) == "manual")
        #expect(FolderSyncRule.Mode(rawValue: "pull") == .pull)
    }

    @Test("isDueByTime and shouldRunOnConnect honor paused and interval")
    func dueByTime() {
        let now = Date()
        var rule = FolderSyncRule(
            id: "notes-sync",
            macPath: "/tmp/Notes Sync",
            phonePath: "/Notes",
            mode: .bisync,
            intervalMinutes: 180,
            paused: false,
            readOnly: false,
            applyVisuals: false,
            lastRunAt: now.addingTimeInterval(-181 * 60),
            lastStatus: .synced
        )
        #expect(rule.isDueByTime == true)
        #expect(rule.shouldRunOnConnect == true)
        rule.lastRunAt = now.addingTimeInterval(-60 * 60)
        #expect(rule.isDueByTime == false)
        #expect(rule.shouldRunOnConnect == false)
        rule.lastRunAt = now.addingTimeInterval(-181 * 60)
        rule.paused = true
        #expect(rule.isDueByTime == false)
        #expect(rule.shouldRunOnConnect == false)
        rule.paused = false
        rule.intervalMinutes = 0
        #expect(rule.isDueByTime == false)
        #expect(rule.shouldRunOnConnect == true)
    }

    @Test("batch title handles single and multiple items")
    func batchTitle() {
        var single = FolderSyncBatch(
            items: [.init(id: "a", name: "Ardia", mode: .bisync, status: .syncing, detail: "bisync")],
            isRunning: true
        )
        #expect(single.title == "Syncing Ardia")
        single.isRunning = false
        single.items[0].status = .error
        #expect(single.title == "Ardia failed")

        let multi = FolderSyncBatch(
            items: [
                .init(id: "a", name: "Music", mode: .pull, status: .upToDate, detail: "Up to date"),
                .init(id: "b", name: "Ardia", mode: .bisync, status: .syncing, detail: "bisync"),
                .init(id: "c", name: "Notes", mode: .copy, status: .waitingPhone, detail: "waiting")
            ],
            isRunning: true
        )
        #expect(multi.completedCount == 1)
        #expect(multi.title == "Syncing 2 of 3")
    }

    @Test("normalizedPhonePath ensures leading slash")
    func normalizedPhonePath() {
        #expect(FolderSyncRule.normalizedPhonePath("Notes") == "/Notes")
        #expect(FolderSyncRule.normalizedPhonePath("/Notes/Sub") == "/Notes/Sub")
    }

    @Test("only rclone exit code 5 is retryable")
    func retryableRcloneExit() {
        #expect(FolderSyncOutcome.isRetryableRcloneExit(5) == true)
        #expect(FolderSyncOutcome.isRetryableRcloneExit(0) == false)
        #expect(FolderSyncOutcome.isRetryableRcloneExit(1) == false)
        #expect(FolderSyncOutcome.isRetryableRcloneExit(3) == false)
        #expect(FolderSyncOutcome.isRetryableRcloneExit(4) == false)
        #expect(FolderSyncOutcome.isRetryableRcloneExit(6) == false)
        #expect(FolderSyncOutcome.isRetryableRcloneExit(7) == false)
    }

    @Test("countLocalFiles skips Finder metadata but keeps normal dotfiles")
    func countLocalFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adbble-foldersync-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data("hello".utf8).write(to: dir.appendingPathComponent("note.txt"))
        try Data("env".utf8).write(to: dir.appendingPathComponent(".env"))
        try Data("junk".utf8).write(to: dir.appendingPathComponent(".DS_Store"))
        try Data("junk".utf8).write(to: dir.appendingPathComponent("._note.txt"))
        try Data("junk".utf8).write(to: dir.appendingPathComponent("Icon\r"))

        let stats = FolderSyncVisuals.countLocalFiles(at: dir.path)
        #expect(stats.count == 2)
        #expect(stats.bytes == 8)
    }

    @Test("applyFinderTag and remove preserve unrelated tags")
    func finderTagPreservation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adbble-tag-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let xattrName = "com.apple.metadata:_kMDItemUserTags"
        let seed = try PropertyListSerialization.data(fromPropertyList: ["Work\n4"], format: .binary, options: 0)
        seed.withUnsafeBytes { raw in
            _ = setxattr(dir.path, xattrName, raw.baseAddress, raw.count, 0, 0)
        }

        FolderSyncVisuals.applyFinderTag(to: dir.path, status: .synced)
        FolderSyncVisuals.remove(from: dir.path)

        let size = getxattr(dir.path, xattrName, nil, 0, 0, 0)
        var buf = Data(count: max(0, size))
        let read = buf.withUnsafeMutableBytes { raw in
            getxattr(dir.path, xattrName, raw.baseAddress, size, 0, 0)
        }
        let tags = try PropertyListSerialization.propertyList(from: buf.prefix(max(0, read)), format: nil) as? [String]
        #expect(tags == ["Work\n4"])
    }
}
