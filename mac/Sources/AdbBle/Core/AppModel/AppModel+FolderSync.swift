import Foundation

extension AppModel {
    // MARK: - Folder Sync engine (one queue, on-connect + one-shot next-due wakeup)

    func startFolderSyncScheduler() {
        // Re-apply Finder tags only when rules exist; never creates files inside folders.
        for rule in folderSyncSession.folderSyncRules where rule.applyVisuals {
            FolderSyncVisuals.applyFinderTag(to: rule.macPath, status: rule.paused ? .paused : rule.lastStatus)
        }
        scheduleNextFolderSyncWakeup()
    }

    func cancelFolderSyncWakeup() {
        folderSyncSession.folderSyncWakeTask?.cancel()
        folderSyncSession.folderSyncWakeTask = nil
    }

    func scheduleNextFolderSyncWakeup() {
        cancelFolderSyncWakeup()
        guard link.isGattConnected, let nextDate = FolderSyncRule.nextDueDate(for: folderSyncSession.folderSyncRules) else {
            return
        }
        let delay = max(1, nextDate.timeIntervalSinceNow)
        folderSyncSession.folderSyncWakeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.link.isGattConnected else { return }
            self.triggerDueFolderSyncs(reason: "schedule")
        }
    }

    func triggerOnConnectFolderSyncs() {
        guard !folderSyncSession.folderSyncRules.isEmpty else { return }
        folderSyncSession.folderSyncConnectTask?.cancel()
        folderSyncSession.folderSyncConnectTask = Task { @MainActor [weak self] in
            // Let BLE + phone Wi-Fi settle before hitting FsServer.
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.link.isGattConnected else { return }
            let ids = self.folderSyncSession.folderSyncRules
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
        let due = folderSyncSession.folderSyncRules.filter(\.isDueByTime)
        guard !due.isEmpty else {
            scheduleNextFolderSyncWakeup()
            return
        }
        if !link.isGattConnected {
            var changed = false
            for rule in due where markFolderWaitingPhone(id: rule.id) {
                changed = true
            }
            if changed { FolderSyncStore.save(folderSyncSession.folderSyncRules) }
            return
        }
        guard folderSyncSession.activeFolderSyncId == nil else { return }
        let ids = due.map(\.id)
        folderSyncSession.folderSyncBatchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runFolderSyncBatch(ids: ids, reason: reason)
            self.scheduleNextFolderSyncWakeup()
        }
    }

    @discardableResult
    private func markFolderWaitingPhone(id: String) -> Bool {
        guard let idx = folderSyncSession.folderSyncRules.firstIndex(where: { $0.id == id }),
              folderSyncSession.folderSyncRules[idx].lastStatus != .waitingPhone else { return false }
        folderSyncSession.folderSyncRules[idx].lastStatus = .waitingPhone
        folderSyncSession.folderSyncRules[idx].lastDetail = "Waiting for phone"
        let rule = folderSyncSession.folderSyncRules[idx]
        if rule.applyVisuals {
            FolderSyncVisuals.applyFinderTag(to: rule.macPath, status: .waitingPhone)
        }
        return true
    }

    func updateFolderSyncRule(_ rule: FolderSyncRule) {
        if let idx = folderSyncSession.folderSyncRules.firstIndex(where: { $0.id == rule.id }) {
            folderSyncSession.folderSyncRules[idx] = rule
        } else {
            folderSyncSession.folderSyncRules.append(rule)
        }
        FolderSyncStore.save(folderSyncSession.folderSyncRules)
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
        guard let idx = folderSyncSession.folderSyncRules.firstIndex(where: { $0.id == id }) else { return nil }
        folderSyncSession.folderSyncRules[idx].paused = paused
        folderSyncSession.folderSyncRules[idx].lastStatus = paused ? .paused : .waitingPhone
        folderSyncSession.folderSyncRules[idx].lastDetail = paused ? "Paused" : "Ready"
        let updated = folderSyncSession.folderSyncRules[idx]
        FolderSyncStore.save(folderSyncSession.folderSyncRules)
        scheduleNextFolderSyncWakeup()
        if updated.applyVisuals {
            FolderSyncVisuals.apply(to: updated.macPath, status: updated.lastStatus, includeIcon: true)
        }
        return updated
    }

    func removeFolderSyncRule(id: String, keepTag: Bool = false) -> FolderSyncRule? {
        guard let idx = folderSyncSession.folderSyncRules.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = folderSyncSession.folderSyncRules.remove(at: idx)
        FolderSyncStore.save(folderSyncSession.folderSyncRules)
        scheduleNextFolderSyncWakeup()
        if !keepTag {
            FolderSyncVisuals.remove(from: removed.macPath)
        }
        return removed
    }

    func cancelFolderSyncBatch() {
        folderSyncSession.folderSyncBatchTask?.cancel()
        folderSyncSession.folderSyncBatchTask = nil
    }

    /// Atomically waits for and claims `activeFolderSyncId` on the main actor.
    @MainActor
    private func acquireFolderSyncSlot(token: String) async -> Bool {
        if folderSyncSession.activeFolderSyncId != nil {
            let waitUntil = Date().addingTimeInterval(60)
            while folderSyncSession.activeFolderSyncId != nil && Date() < waitUntil {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard folderSyncSession.activeFolderSyncId == nil else { return false }
        }
        folderSyncSession.activeFolderSyncId = token
        return true
    }

    /// Runs a batch of folder sync rules over one shared headless WebDAV session
    /// so back-to-back rules avoid N-1 server teardowns and port == 0 races.
    @MainActor
    func runFolderSyncBatch(ids: [String], reason: String) async {
        let queue = ids.compactMap { id in folderSyncSession.folderSyncRules.first(where: { $0.id == id }) }
        guard !queue.isEmpty else { return }
        guard link.isGattConnected else {
            var changed = false
            for rule in queue where markFolderWaitingPhone(id: rule.id) {
                changed = true
            }
            if changed { FolderSyncStore.save(folderSyncSession.folderSyncRules) }
            return
        }
        guard await acquireFolderSyncSlot(token: queue[0].id) else { return }

        let items = queue.map {
            FolderSyncBatch.Item(
                id: $0.id,
                name: $0.displayName,
                mode: $0.mode,
                status: .waitingPhone,
                detail: "waiting"
            )
        }
        folderSyncSession.folderSyncBannerTask?.cancel()
        folderSyncSession.folderSyncBatch = FolderSyncBatch(items: items, isRunning: true)

        var startedServer = false
        var webDavURL = storage.storageServer?.loopbackURL
        if webDavURL == nil {
            let acquired = await acquireHeadlessWebDav()
            webDavURL = acquired.url
            startedServer = acquired.started
        }
        defer {
            if startedServer, storage.isStorageHeadless {
                unmountStorage()
            }
            folderSyncSession.activeFolderSyncId = nil
            finishFolderSyncBatch()
        }

        guard let url = webDavURL else {
            let msg = storage.storageError ?? "Headless WebDAV server did not start"
            for rule in queue {
                finishFolderSync(id: rule.id, status: .error, detail: msg, fileCount: nil, bytes: nil)
                updateBatchItem(id: rule.id, status: .error, detail: msg)
            }
            return
        }

        // Probe phone FsServer once per batch so a dead phone doesn't stall every rule.
        let batchPreflight = await probePhoneFs()
        if let err = batchPreflight.error {
            for rule in queue {
                finishFolderSync(id: rule.id, status: err.status, detail: err.message, fileCount: nil, bytes: nil)
                updateBatchItem(id: rule.id, status: err.status, detail: err.message)
            }
            return
        }

        for rule in queue {
            guard !Task.isCancelled else {
                updateBatchItem(id: rule.id, status: .paused, detail: "stopped")
                continue
            }
            folderSyncSession.activeFolderSyncId = rule.id
            updateBatchItem(id: rule.id, status: .syncing, detail: rule.mode.rawValue)
            let outcome = await performFolderSync(
                id: rule.id,
                webDavURL: url,
                options: (dryRun: false, resync: false, reason: reason, updateBatch: false),
                preflightedFs: batchPreflight.fs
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
        guard let initialRule = folderSyncSession.folderSyncRules.first(where: { $0.id == id }) else {
            return FolderSyncOutcome(ok: false, status: .error, detail: "Sync rule '\(id)' not found", output: "", rule: nil)
        }
        guard link.isGattConnected else {
            if markFolderWaitingPhone(id: id) { FolderSyncStore.save(folderSyncSession.folderSyncRules) }
            return FolderSyncOutcome(
                ok: false, status: .waitingPhone, detail: "Waiting for phone (BLE disconnected)",
                output: "", rule: folderSyncSession.folderSyncRules.first { $0.id == id }, retryable: true
            )
        }
        guard await acquireFolderSyncSlot(token: id) else {
            return FolderSyncOutcome(
                ok: false, status: .waitingPhone, detail: "Another folder sync is still running",
                output: "", rule: folderSyncSession.folderSyncRules.first { $0.id == id }, retryable: true
            )
        }

        folderSyncSession.folderSyncBannerTask?.cancel()
        folderSyncSession.folderSyncBatch = FolderSyncBatch(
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
        var webDavURL = storage.storageServer?.loopbackURL
        if webDavURL == nil {
            let acquired = await acquireHeadlessWebDav()
            webDavURL = acquired.url
            startedServer = acquired.started
        }
        defer {
            if startedServer, storage.isStorageHeadless {
                unmountStorage()
            }
            folderSyncSession.activeFolderSyncId = nil
            finishFolderSyncBatch()
        }

        guard let url = webDavURL else {
            let msg = storage.storageError ?? "Headless WebDAV server did not start"
            if !dryRun {
                finishFolderSync(id: id, status: .error, detail: msg, fileCount: nil, bytes: nil)
            }
            updateBatchItem(id: id, status: .error, detail: msg)
            return FolderSyncOutcome(
                ok: false, status: .error, detail: msg, output: "",
                rule: folderSyncSession.folderSyncRules.first { $0.id == id }, retryable: true
            )
        }

        let outcome = await performFolderSync(
            id: id,
            webDavURL: url,
            options: (dryRun: dryRun, resync: resync, reason: reason, updateBatch: true),
            preflightedFs: nil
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
            while storage.isStorageBusy && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(250))
            }
            if !storage.isStorageBusy, let url = storage.storageServer?.loopbackURL {
                return (url, true)
            }
            guard attempt == 0 else { break }
            try? await Task.sleep(for: .milliseconds(600))
        }
        return (nil, false)
    }

    @MainActor
    private func failFolderSync(
        id: String,
        status: FolderSyncRule.Status,
        message: String,
        output: String = "",
        dryRun: Bool,
        updateBatch: Bool,
        retryable: Bool = false,
        fileCount: Int? = nil,
        bytes: Int64? = nil
    ) -> FolderSyncOutcome {
        if !dryRun {
            finishFolderSync(id: id, status: status, detail: message, fileCount: fileCount, bytes: bytes)
        }
        if updateBatch { updateBatchItem(id: id, status: status, detail: message) }
        return FolderSyncOutcome(
            ok: false,
            status: status,
            detail: message,
            output: output,
            rule: folderSyncSession.folderSyncRules.first { $0.id == id },
            retryable: retryable
        )
    }

    @MainActor
    private func probePhoneFs() async -> (
        fs: PhoneFs?,
        error: (status: FolderSyncRule.Status, message: String, retryable: Bool)?
    ) {
        guard let fs = try? await fsClient() else {
            return (nil, (.waitingPhone, "Phone file server unavailable", true))
        }
        do {
            _ = try await fs.stat("/")
            return (fs, nil)
        } catch let error as FsError {
            let isPermission = if case .needsPermission = error { true } else { false }
            return (nil, (isPermission ? .error : .waitingPhone, error.localizedDescription, !isPermission))
        } catch {
            return (nil, (.waitingPhone, "Phone file server unreachable — keep phone on this Wi-Fi", true))
        }
    }

    @MainActor
    private func canonicalizeIfNeeded(id: String, rule: FolderSyncRule, fs: PhoneFs) async -> String {
        guard rule.lastStatus != .synced && rule.lastStatus != .upToDate else { return rule.phonePath }
        let canonical = (await Self.canonicalPhonePath(fs: fs, path: rule.phonePath)).path
        if canonical != rule.phonePath, let idx = folderSyncSession.folderSyncRules.firstIndex(where: { $0.id == id }) {
            folderSyncSession.folderSyncRules[idx].phonePath = canonical
            FolderSyncStore.save(folderSyncSession.folderSyncRules)
        }
        return canonical
    }

    @MainActor
    private func recordFolderSyncResult(
        _ runResult: (ok: Bool, exitCode: Int32, output: String),
        rule: FolderSyncRule,
        options: (dryRun: Bool, resync: Bool, reason: String, updateBatch: Bool),
        localStats: (count: Int, bytes: Int64)
    ) -> FolderSyncOutcome {
        let id = rule.id
        let (dryRun, resync, reason, updateBatch) = options
        if runResult.ok {
            let trimmed = runResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let changeTokens = ["Skipped copy", "Skipped move", "Skipped delete", ": Copied (", ": Deleted", ": Moved ("]
            let changed = !trimmed.isEmpty && changeTokens.contains { trimmed.contains($0) }
            let status: FolderSyncRule.Status = changed ? .synced : .upToDate
            let detail: String
            if dryRun {
                detail = changed ? "Preview: changes pending" : "Preview: up to date"
            } else {
                detail = changed ? "\(localStats.count) files" : "Up to date"
                finishFolderSync(id: id, status: status, detail: detail, fileCount: localStats.count, bytes: localStats.bytes)
                appendHeadlessSyncRecord(bytes: changed ? localStats.bytes : 0, folder: rule.displayName, failed: false)
                if reason == "manual" && isHeadlessSyncNotifyEnabled {
                    MacNotificationHub.shared.notifyText(title: "\(rule.displayName)", body: detail)
                }
            }
            if updateBatch { updateBatchItem(id: id, status: status, detail: detail) }
            return FolderSyncOutcome(ok: true, status: status, detail: detail, output: runResult.output, rule: folderSyncSession.folderSyncRules.first { $0.id == id })
        }
        let failure = FolderSyncOutcome.classify(
            exitCode: runResult.exitCode,
            output: runResult.output,
            rule: rule,
            dryRun: dryRun,
            resync: resync,
            cancelled: Task.isCancelled
        )
        let status: FolderSyncRule.Status = switch failure.kind {
        case .cancelled: .paused
        case .unreachable: .waitingPhone
        default: .error
        }
        if !dryRun {
            appendHeadlessSyncRecord(bytes: 0, folder: rule.displayName, failed: failure.kind != .cancelled)
            if failure.kind != .cancelled && isHeadlessSyncNotifyEnabled {
                MacNotificationHub.shared.notifyText(title: "\(rule.displayName) sync failed", body: failure.message)
            }
        }
        return failFolderSync(
            id: id,
            status: status,
            message: failure.message,
            output: runResult.output,
            dryRun: dryRun,
            updateBatch: updateBatch,
            retryable: failure.retryable,
            fileCount: localStats.count,
            bytes: localStats.bytes
        )
    }

    @MainActor
    private func performFolderSync(
        id: String,
        webDavURL url: String,
        options: (dryRun: Bool, resync: Bool, reason: String, updateBatch: Bool),
        preflightedFs: PhoneFs?
    ) async -> FolderSyncOutcome {
        let (dryRun, resync, reason, updateBatch) = options
        guard let ruleIdx = folderSyncSession.folderSyncRules.firstIndex(where: { $0.id == id }) else {
            return FolderSyncOutcome(ok: false, status: .error, detail: "Sync rule '\(id)' was removed", output: "", rule: nil)
        }
        var rule = folderSyncSession.folderSyncRules[ruleIdx]

        guard let rclonePath = Self.locateRclone() else {
            return failFolderSync(id: id, status: .error, message: "rclone not found (install with: brew install rclone)", dryRun: false, updateBatch: updateBatch)
        }

        let fs: PhoneFs?
        if let preflightedFs {
            fs = preflightedFs
        } else {
            let probe = await probePhoneFs()
            if let err = probe.error {
                return failFolderSync(id: id, status: err.status, message: err.message, dryRun: dryRun, updateBatch: updateBatch, retryable: err.retryable)
            }
            fs = probe.fs
        }
        if let fs {
            rule.phonePath = await canonicalizeIfNeeded(id: id, rule: rule, fs: fs)
        }

        let macPath = rule.macPath
        let evicted = await Task.detached(priority: .utility) { FolderSyncVisuals.countEvictedCloudFiles(at: macPath) }.value
        if evicted > 0 {
            return failFolderSync(id: id, status: .error, message: "\(evicted) iCloud file(s) not downloaded locally", dryRun: dryRun, updateBatch: updateBatch)
        }

        folderSyncSession.activeFolderSyncId = id
        if !dryRun, let idx = folderSyncSession.folderSyncRules.firstIndex(where: { $0.id == id }) {
            folderSyncSession.folderSyncRules[idx].lastStatus = .syncing
            folderSyncSession.folderSyncRules[idx].lastDetail = "Syncing (\(reason))…"
            if rule.applyVisuals {
                FolderSyncVisuals.applyFinderTag(to: rule.macPath, status: .syncing)
            }
        }

        guard let args = rule.rcloneArguments(url: url, dryRun: dryRun, resync: resync) else {
            return failFolderSync(id: id, status: .error, message: "Pull skipped: readOnly rules cannot write to Mac", dryRun: dryRun, updateBatch: updateBatch)
        }

        appendLog("folder sync · \(rule.displayName) (\(rule.mode.rawValue)\(dryRun ? " dry-run" : ""))")
        var runResult = await Self.execRclone(path: rclonePath, arguments: args)
        if !runResult.ok && !dryRun && !Task.isCancelled {
            let first = FolderSyncOutcome.classify(exitCode: runResult.exitCode, output: runResult.output, rule: rule, dryRun: dryRun, resync: resync)
            if first.kind == .missingBaseline, rule.mode == .bisync, !rule.readOnly, !resync {
                appendLog("folder sync · \(rule.displayName) auto-resyncing missing bisync state")
                runResult = await Self.execRclone(path: rclonePath, arguments: args + ["--resync"])
            } else if first.retryable {
                try? await Task.sleep(for: .seconds(2))
                if link.isGattConnected && !Task.isCancelled {
                    appendLog("folder sync · retrying \(rule.displayName) once")
                    runResult = await Self.execRclone(path: rclonePath, arguments: args)
                }
            }
        }

        let localStats = await Task.detached(priority: .utility) {
            FolderSyncVisuals.countLocalFiles(at: macPath)
        }.value
        return recordFolderSyncResult(
            runResult, rule: rule, options: options, localStats: localStats
        )
    }

    private func finishFolderSync(
        id: String,
        status: FolderSyncRule.Status,
        detail: String,
        fileCount: Int?,
        bytes: Int64?
    ) {
        guard let idx = folderSyncSession.folderSyncRules.firstIndex(where: { $0.id == id }) else { return }
        folderSyncSession.folderSyncRules[idx].lastRunAt = Date()
        folderSyncSession.folderSyncRules[idx].lastStatus = status
        folderSyncSession.folderSyncRules[idx].lastDetail = detail
        if let fileCount { folderSyncSession.folderSyncRules[idx].lastFileCount = fileCount }
        if let bytes { folderSyncSession.folderSyncRules[idx].lastBytes = bytes }
        let updated = folderSyncSession.folderSyncRules[idx]
        FolderSyncStore.save(folderSyncSession.folderSyncRules)
        if updated.applyVisuals {
            FolderSyncVisuals.apply(to: updated.macPath, status: status, includeIcon: true)
        }
    }

    private func updateBatchItem(id: String, status: FolderSyncRule.Status, detail: String) {
        guard var batch = folderSyncSession.folderSyncBatch,
              let idx = batch.items.firstIndex(where: { $0.id == id }) else { return }
        batch.items[idx].status = status
        batch.items[idx].detail = detail
        folderSyncSession.folderSyncBatch = batch
    }

    private func finishFolderSyncBatch() {
        guard var batch = folderSyncSession.folderSyncBatch else { return }
        batch.isRunning = false
        folderSyncSession.folderSyncBatch = batch
        folderSyncSession.folderSyncBannerTask?.cancel()
        let delay: Duration = batch.errorCount > 0 ? .seconds(12) : .seconds(6)
        folderSyncSession.folderSyncBannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.folderSyncSession.activeFolderSyncId == nil else { return }
            self.folderSyncSession.folderSyncBatch = nil
        }
    }

    func dismissFolderSyncBatch() {
        folderSyncSession.folderSyncBannerTask?.cancel()
        folderSyncSession.folderSyncBannerTask = nil
        folderSyncSession.folderSyncBatch = nil
    }

    static func locateRclone() -> String? {
        let fm = FileManager.default
        let fixed = [
            "/opt/homebrew/bin/rclone",
            "/usr/local/bin/rclone",
            "/usr/bin/rclone"
        ]
        if let found = fixed.first(where: { fm.isExecutableFile(atPath: $0) }) {
            return found
        }
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
            let candidate = "\(dir)/rclone"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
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
                let buffer = RollingOutputBuffer(maxBytes: 65_536)
                handle.readabilityHandler = { fh in
                    let chunk = fh.availableData
                    guard !chunk.isEmpty else { return }
                    buffer.append(chunk)
                }
                process.terminationHandler = { proc in
                    handle.readabilityHandler = nil
                    let tail = handle.readDataToEndOfFile()
                    buffer.append(tail)
                    continuation.resume(returning: (proc.terminationStatus == 0, proc.terminationStatus, buffer.string()))
                }
                do {
                    try process.run()
                } catch {
                    handle.readabilityHandler = nil
                    continuation.resume(returning: (false, -1, error.localizedDescription))
                }
            }
        } onCancel: {
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if process.isRunning && pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
    }
}
