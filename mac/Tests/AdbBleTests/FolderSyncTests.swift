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

    @Test("rcloneArguments bounds retries and timeouts across modes")
    func rcloneArguments() {
        let base = FolderSyncRule(
            id: "notes",
            macPath: "/tmp/Notes",
            phonePath: "Notes",
            mode: .bisync,
            intervalMinutes: 180,
            paused: false,
            readOnly: false,
            applyVisuals: false,
            lastRunAt: nil,
            lastStatus: .waitingPhone
        )
        let bisyncArgs = base.rcloneArguments(url: "http://127.0.0.1:9999/", dryRun: true, resync: true)
        #expect(bisyncArgs?.prefix(3).elementsEqual(["bisync", "/tmp/Notes", ":webdav:/Notes"]) == true)
        #expect(bisyncArgs?.contains("--resync") == true)
        #expect(bisyncArgs?.contains("--dry-run") == true)
        #expect(bisyncArgs?.contains("--max-delete") == true)
        #expect(bisyncArgs?.contains("--retries") == true)
        #expect(bisyncArgs?.contains("--low-level-retries") == true)
        if let idx = bisyncArgs?.firstIndex(of: "--low-level-retries"), let args = bisyncArgs, idx + 1 < args.count {
            #expect(args[idx + 1] == "2")
        }
        #expect(bisyncArgs?.contains("--contimeout") == true)
        #expect(bisyncArgs?.contains("10s") == true)
        #expect(bisyncArgs?.contains("--timeout") == true)
        #expect(bisyncArgs?.contains("30s") == true)

        var readOnlyPull = base
        readOnlyPull.mode = .pull
        readOnlyPull.readOnly = true
        #expect(readOnlyPull.rcloneArguments(url: "http://127.0.0.1:9999/", dryRun: false, resync: false) == nil)

        var copyRule = base
        copyRule.mode = .copy
        let copyArgs = copyRule.rcloneArguments(url: "http://127.0.0.1:9999/", dryRun: false, resync: false)
        #expect(copyArgs?.prefix(3).elementsEqual(["copy", "/tmp/Notes", ":webdav:/Notes"]) == true)
        #expect(copyArgs?.contains("--max-delete") == false)
    }

    @Test("classify maps rclone failures to actionable kinds")
    func classifyFailures() {
        let rule = FolderSyncRule(
            id: "docs-sync",
            macPath: "/tmp/Docs",
            phonePath: "/Docs",
            mode: .bisync,
            intervalMinutes: 0,
            paused: false,
            readOnly: false,
            applyVisuals: false,
            lastRunAt: nil,
            lastStatus: .error
        )

        let cancelled = FolderSyncOutcome.classify(exitCode: 1, output: "anything", rule: rule, dryRun: false, resync: false, cancelled: true)
        #expect(cancelled.kind == .cancelled)
        #expect(cancelled.message == "Stopped")
        #expect(cancelled.retryable == false)

        let missingDry = FolderSyncOutcome.classify(exitCode: 1, output: "cannot find prior Path1", rule: rule, dryRun: true, resync: false)
        #expect(missingDry.kind == .missingBaseline)
        #expect(missingDry.message == "No bisync baseline yet; re-run with --resync")

        let tooMany = FolderSyncOutcome.classify(exitCode: 7, output: "2026/12/30 15:40:00 ERROR : Failed to bisync: too many deletes", rule: rule, dryRun: false, resync: false)
        #expect(tooMany.kind == .tooManyDeletes)
        #expect(tooMany.message == "Too many deletes; verify folder then run: adbble sync run docs-sync --resync")
        #expect(tooMany.retryable == false)

        let locked = FolderSyncOutcome.classify(exitCode: 1, output: "prior lock file found: foo.lck", rule: rule, dryRun: false, resync: false)
        #expect(locked.kind == .locked)
        #expect(locked.retryable == false)

        let unrelatedLockName = FolderSyncOutcome.classify(exitCode: 1, output: "ERROR : failed to copy 'my lock file.txt'", rule: rule, dryRun: false, resync: false)
        #expect(unrelatedLockName.kind == .other)

        let unreachable = FolderSyncOutcome.classify(exitCode: 5, output: "PROPFIND /Docs: dial tcp 192.168.1.80:38491: i/o timeout", rule: rule, dryRun: false, resync: false)
        #expect(unreachable.kind == .unreachable)
        #expect(unreachable.retryable == true)

        let singleFileTimeout = FolderSyncOutcome.classify(exitCode: 1, output: "ERROR : video.mp4: read timed out", rule: rule, dryRun: false, resync: false)
        #expect(singleFileTimeout.kind == .other)

        let other = FolderSyncOutcome.classify(exitCode: 1, output: "2026/12/30 15:40:00 ERROR : permission denied\n", rule: rule, dryRun: false, resync: false)
        #expect(other.kind == .other)
        #expect(other.message == "permission denied")
        #expect(other.retryable == false)
    }

    @Test("RollingOutputBuffer keeps trailing bytes only")
    func rollingOutputBuffer() {
        let buf = RollingOutputBuffer(maxBytes: 8)
        buf.append(Data("12345".utf8))
        buf.append(Data("67890".utf8))
        #expect(buf.string() == "34567890")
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
