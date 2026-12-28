import Foundation

extension AppModel {
    // MARK: - Folder Sync engine (one queue, on-connect + one-shot next-due wakeup)

    func startFolderSyncScheduler() {
        // Re-apply Finder tags only when rules exist; never creates files inside folders.
        for rule in folderSyncRules where rule.applyVisuals {
            FolderSyncVisuals.applyFinderTag(to: rule.macPath, status: rule.paused ? .paused : rule.lastStatus)
        }
        scheduleNextFolderSyncWakeup()
    }

    func cancelFolderSyncWakeup() {
        folderSyncWakeTask?.cancel()
        folderSyncWakeTask = nil
    }

    func scheduleNextFolderSyncWakeup() {
        cancelFolderSyncWakeup()
        guard isGattConnected, let nextDate = FolderSyncRule.nextDueDate(for: folderSyncRules) else {
            return
        }
        let delay = max(1, nextDate.timeIntervalSinceNow)
        folderSyncWakeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.isGattConnected else { return }
            self.triggerDueFolderSyncs(reason: "schedule")
        }
    }

    func triggerOnConnectFolderSyncs() {
        guard !folderSyncRules.isEmpty else { return }
        folderSyncConnectTask?.cancel()
        folderSyncConnectTask = Task { @MainActor [weak self] in
            // Let BLE + phone Wi-Fi settle before hitting FsServer.
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.isGattConnected else { return }
            let ids = self.folderSyncRules
                .filter(\.shouldRunOnConnect)
                .map(\.id)
            if !ids.isEmpty {
                self.appendLog("folder sync · on-connect batch for \(ids.count) rule(s)")
                await self.runFolderSyncBatch(ids: ids, reason: "connect")
            }
            self.scheduleNextFolderSyncWakeup()
        }
    }

    func triggerDueFolderSyncs(reason: String) {
        let due = folderSyncRules.filter(\.isDueByTime)
        guard !due.isEmpty else {
            scheduleNextFolderSyncWakeup()
            return
        }
        if !isGattConnected {
            var changed = false
            for rule in due where markFolderWaitingPhone(id: rule.id) {
                changed = true
            }
            if changed { FolderSyncStore.save(folderSyncRules) }
            return
        }
        guard activeFolderSyncId == nil else { return }
        let ids = due.map(\.id)
        folderSyncBatchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runFolderSyncBatch(ids: ids, reason: reason)
            self.scheduleNextFolderSyncWakeup()
        }
    }

    @discardableResult
    private func markFolderWaitingPhone(id: String) -> Bool {
        guard let idx = folderSyncRules.firstIndex(where: { $0.id == id }),
              folderSyncRules[idx].lastStatus != .waitingPhone else { return false }
        folderSyncRules[idx].lastStatus = .waitingPhone
        folderSyncRules[idx].lastDetail = "Waiting for phone"
        let rule = folderSyncRules[idx]
        if rule.applyVisuals {
            FolderSyncVisuals.applyFinderTag(to: rule.macPath, status: .waitingPhone)
        }
        return true
    }

    func updateFolderSyncRule(_ rule: FolderSyncRule) {
        if let idx = folderSyncRules.firstIndex(where: { $0.id == rule.id }) {
            folderSyncRules[idx] = rule
        } else {
            folderSyncRules.append(rule)
        }
        FolderSyncStore.save(folderSyncRules)
        scheduleNextFolderSyncWakeup()
        if rule.applyVisuals {
            FolderSyncVisuals.apply(
                to: rule.macPath,
                status: rule.paused ? .paused : rule.lastStatus,
                includeIcon: true
            )
        }
    }

    func setFolderSyncPaused(id: String, paused: Bool) -> FolderSyncRule? {
        guard let idx = folderSyncRules.firstIndex(where: { $0.id == id }) else { return nil }
        folderSyncRules[idx].paused = paused
        folderSyncRules[idx].lastStatus = paused ? .paused : .waitingPhone
        folderSyncRules[idx].lastDetail = paused ? "Paused" : "Ready"
        let updated = folderSyncRules[idx]
        FolderSyncStore.save(folderSyncRules)
        scheduleNextFolderSyncWakeup()
        if updated.applyVisuals {
            FolderSyncVisuals.apply(to: updated.macPath, status: updated.lastStatus, includeIcon: true)
        }
        return updated
    }

    func removeFolderSyncRule(id: String, keepTag: Bool = false) -> FolderSyncRule? {
        guard let idx = folderSyncRules.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = folderSyncRules.remove(at: idx)
        FolderSyncStore.save(folderSyncRules)
        scheduleNextFolderSyncWakeup()
        if !keepTag {
            FolderSyncVisuals.remove(from: removed.macPath)
        }
        return removed
    }

    func cancelFolderSyncBatch() {
        folderSyncBatchTask?.cancel()
        folderSyncBatchTask = nil
    }

    /// Runs a batch of folder sync rules over one shared headless WebDAV session
    /// so back-to-back rules avoid N-1 server teardowns and port == 0 races.
    @MainActor
    func runFolderSyncBatch(ids: [String], reason: String) async {
        let queue = ids.compactMap { id in folderSyncRules.first(where: { $0.id == id }) }
        guard !queue.isEmpty else { return }
        guard isGattConnected else {
            var changed = false
            for rule in queue where markFolderWaitingPhone(id: rule.id) {
                changed = true
            }
            if changed { FolderSyncStore.save(folderSyncRules) }
            return
        }
        if activeFolderSyncId != nil {
            let waitUntil = Date().addingTimeInterval(60)
            while activeFolderSyncId != nil && Date() < waitUntil {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard activeFolderSyncId == nil else { return }
        }

        let items = queue.map {
            FolderSyncBatch.Item(
                id: $0.id,
                name: $0.displayName,
                mode: $0.mode,
                status: .waitingPhone,
                detail: "waiting"
            )
        }
        folderSyncBannerTask?.cancel()
        folderSyncBatch = FolderSyncBatch(items: items, isRunning: true)

        var startedServer = false
        var webDavURL = storageServer?.loopbackURL
        if webDavURL == nil {
            let acquired = await acquireHeadlessWebDav()
            webDavURL = acquired.url
            startedServer = acquired.started
        }
        defer {
            if startedServer, isStorageHeadless {
                unmountStorage()
            }
            activeFolderSyncId = nil
            finishFolderSyncBatch()
        }

        guard let url = webDavURL else {
            let msg = storageError ?? "Headless WebDAV server did not start"
            for rule in queue {
                finishFolderSync(id: rule.id, status: .error, detail: msg, fileCount: nil, bytes: nil)
                updateBatchItem(id: rule.id, status: .error, detail: msg)
            }
            return
        }

        for rule in queue {
            guard !Task.isCancelled else {
                updateBatchItem(id: rule.id, status: .paused, detail: "stopped")
                continue
            }
            updateBatchItem(id: rule.id, status: .syncing, detail: rule.mode.rawValue)
            let outcome = await performFolderSync(
                id: rule.id,
                webDavURL: url,
                dryRun: false,
                resync: false,
                reason: reason,
                updateBatch: false
            )
            updateBatchItem(id: rule.id, status: outcome.status, detail: outcome.detail)
        }
    }

    /// Runs a single folder sync inside the serialized queue. Acquires the
    /// headless WebDAV server only when nothing is serving, and releases it
    /// only if this run started it (never yanks a Finder mount).
    @MainActor
    @discardableResult
    func runFolderSync(
        id: String,
        dryRun: Bool = false,
        resync: Bool = false,
        reason: String = "manual"
    ) async -> FolderSyncOutcome {
        guard let initialRule = folderSyncRules.first(where: { $0.id == id }) else {
            return FolderSyncOutcome(ok: false, status: .error, detail: "Sync rule '\(id)' not found", output: "", rule: nil)
        }
        if activeFolderSyncId != nil {
            let waitUntil = Date().addingTimeInterval(60)
            while activeFolderSyncId != nil && Date() < waitUntil {
                try? await Task.sleep(for: .milliseconds(250))
            }
            if activeFolderSyncId != nil {
                return FolderSyncOutcome(
                    ok: false, status: .waitingPhone, detail: "Another folder sync is still running",
                    output: "", rule: folderSyncRules.first { $0.id == id }, retryable: true
                )
            }
        }
        guard isGattConnected else {
            if markFolderWaitingPhone(id: id) { FolderSyncStore.save(folderSyncRules) }
            return FolderSyncOutcome(
                ok: false, status: .waitingPhone, detail: "Waiting for phone (BLE disconnected)",
                output: "", rule: folderSyncRules.first { $0.id == id }, retryable: true
            )
        }

        folderSyncBannerTask?.cancel()
        folderSyncBatch = FolderSyncBatch(
            items: [FolderSyncBatch.Item(
                id: initialRule.id,
                name: initialRule.displayName,
                mode: initialRule.mode,
                status: .syncing,
                detail: dryRun ? "preview" : initialRule.mode.rawValue
            )],
            isRunning: true
        )

        var startedServer = false
        var webDavURL = storageServer?.loopbackURL
        if webDavURL == nil {
            let acquired = await acquireHeadlessWebDav()
            webDavURL = acquired.url
            startedServer = acquired.started
        }
        defer {
            if startedServer, isStorageHeadless {
                unmountStorage()
            }
            activeFolderSyncId = nil
            finishFolderSyncBatch()
        }

        guard let url = webDavURL else {
            let msg = storageError ?? "Headless WebDAV server did not start"
            if !dryRun {
                finishFolderSync(id: id, status: .error, detail: msg, fileCount: nil, bytes: nil)
            }
            updateBatchItem(id: id, status: .error, detail: msg)
            return FolderSyncOutcome(
                ok: false, status: .error, detail: msg, output: "",
                rule: folderSyncRules.first { $0.id == id }, retryable: true
            )
        }

        let outcome = await performFolderSync(
            id: id,
            webDavURL: url,
            dryRun: dryRun,
            resync: resync,
            reason: reason,
            updateBatch: true
        )
        scheduleNextFolderSyncWakeup()
        return outcome
    }

    @MainActor
    private func acquireHeadlessWebDav() async -> (url: String?, started: Bool) {
        // One retry covers back-to-back runs while phone FsServer is still tearing down (port == 0).
        for attempt in 0..<2 {
            mountStorage(headless: true)
            let deadline = Date().addingTimeInterval(30)
            while isStorageBusy && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(250))
            }
            if !isStorageBusy, let url = storageServer?.loopbackURL {
                return (url, true)
            }
            guard attempt == 0 else { break }
            try? await Task.sleep(for: .milliseconds(600))
        }
        return (nil, false)
    }

    @MainActor
    private func performFolderSync(
        id: String,
        webDavURL url: String,
        dryRun: Bool,
        resync: Bool,
        reason: String,
        updateBatch: Bool
    ) async -> FolderSyncOutcome {
        guard let ruleIdx = folderSyncRules.firstIndex(where: { $0.id == id }) else {
            return FolderSyncOutcome(ok: false, status: .error, detail: "Sync rule '\(id)' was removed", output: "", rule: nil)
        }
        var rule = folderSyncRules[ruleIdx]
        guard let rclonePath = Self.locateRclone() else {
            let msg = "rclone not found (install with: brew install rclone)"
            finishFolderSync(id: id, status: .error, detail: msg, fileCount: nil, bytes: nil)
            if updateBatch { updateBatchItem(id: id, status: .error, detail: msg) }
            return FolderSyncOutcome(ok: false, status: .error, detail: msg, output: "", rule: folderSyncRules.first { $0.id == id })
        }
        if let blocked = await prepareFolderSyncRule(&rule, id: id, dryRun: dryRun, reason: reason, updateBatch: updateBatch) {
            return blocked
        }
        guard let args = buildRcloneArgs(rule: rule, url: url, dryRun: dryRun, resync: resync) else {
            let msg = "Pull skipped: readOnly rules cannot write to Mac"
            if !dryRun { finishFolderSync(id: id, status: .error, detail: msg, fileCount: nil, bytes: nil) }
            if updateBatch { updateBatchItem(id: id, status: .error, detail: msg) }
            return FolderSyncOutcome(ok: false, status: .error, detail: msg, output: "", rule: rule)
        }
        appendLog("folder sync · \(rule.displayName) (\(rule.mode.rawValue)\(dryRun ? " dry-run" : ""))")
        let runResult = await runRcloneWithRetry(
            rclonePath: rclonePath, args: args, rule: rule, dryRun: dryRun, resync: resync
        )
        return await finalizeFolderSyncResult(
            id: id, rule: rule, runResult: runResult,
            options: (dryRun: dryRun, resync: resync, reason: reason, updateBatch: updateBatch)
        )
    }

    @MainActor
    private func prepareFolderSyncRule(
        _ rule: inout FolderSyncRule, id: String, dryRun: Bool, reason: String, updateBatch: Bool
    ) async -> FolderSyncOutcome? {
        // Skip BLE canonicalization only when the rule already succeeded previously.
        if rule.lastStatus != .synced && rule.lastStatus != .upToDate, let fs = try? await fsClient() {
            let canonical = (await Self.canonicalPhonePath(fs: fs, path: rule.phonePath)).path
            if canonical != rule.phonePath, let idx = folderSyncRules.firstIndex(where: { $0.id == id }) {
                rule.phonePath = canonical
                folderSyncRules[idx].phonePath = canonical
                FolderSyncStore.save(folderSyncRules)
            }
        }
        let macPath = rule.macPath
        let evicted = await Task.detached(priority: .utility) {
            FolderSyncVisuals.countEvictedCloudFiles(at: macPath)
        }.value
        if evicted > 0 {
            let msg = "\(evicted) iCloud file(s) not downloaded locally"
            if !dryRun { finishFolderSync(id: id, status: .error, detail: msg, fileCount: nil, bytes: nil) }
            if updateBatch { updateBatchItem(id: id, status: .error, detail: msg) }
            return FolderSyncOutcome(ok: false, status: .error, detail: msg, output: "", rule: folderSyncRules.first { $0.id == id })
        }
        activeFolderSyncId = id
        if !dryRun, let idx = folderSyncRules.firstIndex(where: { $0.id == id }) {
            folderSyncRules[idx].lastStatus = .syncing
            folderSyncRules[idx].lastDetail = "Syncing (\(reason))…"
            if rule.applyVisuals { FolderSyncVisuals.applyFinderTag(to: rule.macPath, status: .syncing) }
        }
        return nil
    }

    private func buildRcloneArgs(rule: FolderSyncRule, url: String, dryRun: Bool, resync: Bool) -> [String]? {
        let remoteSpec = ":webdav:\(FolderSyncRule.normalizedPhonePath(rule.phonePath))"
        var args: [String] = []
        switch rule.mode {
        case .bisync where !rule.readOnly:
            args.append(contentsOf: ["bisync", rule.macPath, remoteSpec])
            if resync { args.append("--resync") }
            // rclone default: tolerates normal app/browser chunk rotation while blocking >50% wipes.
            args.append(contentsOf: ["--max-delete", "50"])
        case .pull:
            if rule.readOnly { return nil }
            args.append(contentsOf: ["copy", remoteSpec, rule.macPath])
        case .copy, .bisync:
            args.append(contentsOf: ["copy", rule.macPath, remoteSpec])
        }
        args.append(contentsOf: [
            "--config", "/dev/null", "--webdav-url", url, "--webdav-vendor", "other",
            "--transfers", "4", "--checkers", "4", "--size-only",
            "--exclude", ".DS_Store", "--exclude", "._*",
            "--exclude", "Icon\r", "--exclude", "Icon\u{240D}", "--exclude", ".git/**",
            "--stats", "0", "--log-level", "NOTICE"
        ])
        if dryRun { args.append("--dry-run") }
        return args
    }

    @MainActor
    private func runRcloneWithRetry(
        rclonePath: String, args: [String], rule: FolderSyncRule, dryRun: Bool, resync: Bool
    ) async -> (ok: Bool, exitCode: Int32, output: String) {
        var runResult = await Self.execRclone(path: rclonePath, arguments: args)
        guard !runResult.ok, !dryRun, !Task.isCancelled else { return runResult }
        if rule.mode == .bisync, !rule.readOnly, !resync,
           runResult.output.contains("cannot find prior Path") {
            appendLog("folder sync · \(rule.displayName) auto-resyncing missing bisync state")
            runResult = await Self.execRclone(path: rclonePath, arguments: args + ["--resync"])
        } else if FolderSyncOutcome.isRetryableRcloneExit(runResult.exitCode) {
            try? await Task.sleep(for: .seconds(2))
            if isGattConnected && !Task.isCancelled {
                appendLog("folder sync · retrying \(rule.displayName) once")
                runResult = await Self.execRclone(path: rclonePath, arguments: args)
            }
        }
        return runResult
    }

    @MainActor
    private func finalizeFolderSyncResult(
        id: String, rule: FolderSyncRule,
        runResult: (ok: Bool, exitCode: Int32, output: String),
        options: (dryRun: Bool, resync: Bool, reason: String, updateBatch: Bool)
    ) async -> FolderSyncOutcome {
        let (dryRun, resync, reason, updateBatch) = options
        let macPath = rule.macPath
        let localStats = await Task.detached(priority: .utility) {
            FolderSyncVisuals.countLocalFiles(at: macPath)
        }.value
        if runResult.ok {
            let trimmed = runResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let changeTokens = ["Skipped copy", "Skipped move", "Skipped delete", ": Copied (", ": Deleted", ": Moved ("]
            let changed = !trimmed.isEmpty && changeTokens.contains { trimmed.contains($0) }
            let status: FolderSyncRule.Status = changed ? .synced : .upToDate
            let detail = dryRun
                ? (changed ? "Preview: changes pending" : "Preview: up to date")
                : (changed ? "\(localStats.count) files" : "Up to date")
            if !dryRun {
                finishFolderSync(id: id, status: status, detail: detail, fileCount: localStats.count, bytes: localStats.bytes)
                appendHeadlessSyncRecord(bytes: changed ? localStats.bytes : 0, folder: rule.displayName, failed: false)
                if reason == "manual" && isHeadlessSyncNotifyEnabled {
                    MacNotificationHub.shared.notifyText(title: "\(rule.displayName)", body: detail)
                }
            }
            if updateBatch { updateBatchItem(id: id, status: status, detail: detail) }
            return FolderSyncOutcome(ok: true, status: status, detail: detail, output: runResult.output, rule: folderSyncRules.first { $0.id == id })
        }
        let shortError = formatRcloneError(runResult, rule: rule, dryRun: dryRun, resync: resync)
        let status: FolderSyncRule.Status = Task.isCancelled ? .paused : .error
        if !dryRun {
            finishFolderSync(id: id, status: status, detail: shortError, fileCount: localStats.count, bytes: localStats.bytes)
            appendHeadlessSyncRecord(bytes: 0, folder: rule.displayName, failed: !Task.isCancelled)
            if !Task.isCancelled && isHeadlessSyncNotifyEnabled {
                MacNotificationHub.shared.notifyText(title: "\(rule.displayName) sync failed", body: shortError)
            }
        }
        if updateBatch { updateBatchItem(id: id, status: status, detail: shortError) }
        return FolderSyncOutcome(
            ok: false, status: status, detail: shortError, output: runResult.output,
            rule: folderSyncRules.first { $0.id == id },
            retryable: !Task.isCancelled && FolderSyncOutcome.isRetryableRcloneExit(runResult.exitCode)
        )
    }

    private func formatRcloneError(
        _ runResult: (ok: Bool, exitCode: Int32, output: String),
        rule: FolderSyncRule, dryRun: Bool, resync: Bool
    ) -> String {
        if Task.isCancelled { return "Stopped" }
        if dryRun, rule.mode == .bisync, !resync, runResult.output.contains("cannot find prior Path") {
            return "No bisync baseline yet; re-run with --resync"
        }
        let rawError = runResult.output
            .split(separator: "\n")
            .map(String.init)
            .last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
            ?? "rclone exited with code \(runResult.exitCode)"
        return rawError.replacingOccurrences(
            of: #"^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} [A-Z]+:\s*"#,
            with: "",
            options: .regularExpression
        )
    }

    private func finishFolderSync(
        id: String,
        status: FolderSyncRule.Status,
        detail: String,
        fileCount: Int?,
        bytes: Int64?
    ) {
        guard let idx = folderSyncRules.firstIndex(where: { $0.id == id }) else { return }
        folderSyncRules[idx].lastRunAt = Date()
        folderSyncRules[idx].lastStatus = status
        folderSyncRules[idx].lastDetail = detail
        if let fileCount { folderSyncRules[idx].lastFileCount = fileCount }
        if let bytes { folderSyncRules[idx].lastBytes = bytes }
        let updated = folderSyncRules[idx]
        FolderSyncStore.save(folderSyncRules)
        if updated.applyVisuals {
            FolderSyncVisuals.apply(to: updated.macPath, status: status, includeIcon: true)
        }
    }

    private func updateBatchItem(id: String, status: FolderSyncRule.Status, detail: String) {
        guard var batch = folderSyncBatch,
              let idx = batch.items.firstIndex(where: { $0.id == id }) else { return }
        batch.items[idx].status = status
        batch.items[idx].detail = detail
        folderSyncBatch = batch
    }

    private func finishFolderSyncBatch() {
        guard var batch = folderSyncBatch else { return }
        batch.isRunning = false
        folderSyncBatch = batch
        folderSyncBannerTask?.cancel()
        let delay: Duration = batch.errorCount > 0 ? .seconds(12) : .seconds(6)
        folderSyncBannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.activeFolderSyncId == nil else { return }
            self.folderSyncBatch = nil
        }
    }

    func dismissFolderSyncBatch() {
        folderSyncBannerTask?.cancel()
        folderSyncBannerTask = nil
        folderSyncBatch = nil
    }

    static func locateRclone() -> String? {
        let candidates = [
            "/opt/homebrew/bin/rclone",
            "/usr/local/bin/rclone",
            "/usr/bin/rclone"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    private static func execRclone(
        path: String,
        arguments: [String]
    ) async -> (ok: Bool, exitCode: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let pipe = Pipe()
                let handle = pipe.fileHandleForReading
                process.standardOutput = pipe
                process.standardError = pipe
                let lock = NSLock()
                var buffer = Data()
                handle.readabilityHandler = { fh in
                    let chunk = fh.availableData
                    guard !chunk.isEmpty else { return }
                    lock.lock()
                    buffer.append(chunk)
                    lock.unlock()
                }
                process.terminationHandler = { proc in
                    handle.readabilityHandler = nil
                    let tail = handle.readDataToEndOfFile()
                    lock.lock()
                    buffer.append(tail)
                    let text = String(data: buffer, encoding: .utf8) ?? ""
                    lock.unlock()
                    continuation.resume(returning: (proc.terminationStatus == 0, proc.terminationStatus, text))
                }
                do {
                    try process.run()
                } catch {
                    handle.readabilityHandler = nil
                    continuation.resume(returning: (false, -1, error.localizedDescription))
                }
            }
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }
    }
}
