import Foundation

extension AppModel {
    // MARK: - Folder Sync engine (one queue, timer + on-connect triggers)

    func startFolderSyncScheduler() {
        // Re-apply Finder tags only when rules exist; never creates files inside folders.
        for rule in folderSyncRules where rule.applyVisuals {
            FolderSyncVisuals.applyFinderTag(to: rule.macPath, status: rule.paused ? .paused : rule.lastStatus)
        }
        syncFolderSyncScheduler()
    }

    private func syncFolderSyncScheduler() {
        if folderSyncRules.isEmpty {
            folderSyncTimer?.invalidate()
            folderSyncTimer = nil
            return
        }
        guard folderSyncTimer == nil else { return }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.triggerDueFolderSyncs(reason: "schedule")
            }
        }
        timer.tolerance = 15
        RunLoop.main.add(timer, forMode: .common)
        folderSyncTimer = timer
    }

    func triggerOnConnectFolderSyncs() {
        guard !folderSyncRules.isEmpty else { return }
        folderSyncConnectTask?.cancel()
        folderSyncConnectTask = Task { @MainActor [weak self] in
            // Let BLE + phone Wi-Fi settle before hitting FsServer.
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.isGattConnected else { return }
            let ids = self.folderSyncRules
                .filter { !$0.paused && $0.onConnect }
                .map(\.id)
            guard !ids.isEmpty else { return }
            self.appendLog("folder sync · on-connect trigger for \(ids.count) rule(s)")
            for id in ids {
                await self.runFolderSync(id: id, dryRun: false, resync: false, reason: "connect")
            }
        }
    }

    func triggerDueFolderSyncs(reason: String) {
        let due = folderSyncRules.filter { $0.isDueByTime }
        guard !due.isEmpty else { return }
        if !isGattConnected {
            var changed = false
            for rule in due where markFolderWaitingPhone(id: rule.id) {
                changed = true
            }
            if changed { FolderSyncStore.save(folderSyncRules) }
            return
        }
        guard activeFolderSyncId == nil else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            for rule in due {
                await self.runFolderSync(id: rule.id, dryRun: false, resync: false, reason: reason)
            }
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
        syncFolderSyncScheduler()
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
        if updated.applyVisuals {
            FolderSyncVisuals.apply(to: updated.macPath, status: updated.lastStatus, includeIcon: true)
        }
        return updated
    }

    func removeFolderSyncRule(id: String, keepTag: Bool = false) -> FolderSyncRule? {
        guard let idx = folderSyncRules.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = folderSyncRules.remove(at: idx)
        FolderSyncStore.save(folderSyncRules)
        syncFolderSyncScheduler()
        if !keepTag {
            FolderSyncVisuals.remove(from: removed.macPath)
        }
        return removed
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
        guard folderSyncRules.contains(where: { $0.id == id }) else {
            return FolderSyncOutcome(ok: false, status: .error, detail: "Sync rule '\(id)' not found", output: "", rule: nil)
        }
        // Single-file queue: wait until any active folder sync finishes.
        if activeFolderSyncId != nil {
            let waitUntil = Date().addingTimeInterval(60)
            while activeFolderSyncId != nil && Date() < waitUntil {
                try? await Task.sleep(for: .milliseconds(250))
            }
            if activeFolderSyncId != nil {
                return FolderSyncOutcome(
                    ok: false, status: .waitingPhone, detail: "Another folder sync is still running",
                    output: "", rule: folderSyncRules.first { $0.id == id }
                )
            }
        }
        // Re-lookup after awaiting so removals/reorders never index out of bounds.
        guard let ruleIdx = folderSyncRules.firstIndex(where: { $0.id == id }) else {
            return FolderSyncOutcome(ok: false, status: .error, detail: "Sync rule '\(id)' was removed", output: "", rule: nil)
        }
        var rule = folderSyncRules[ruleIdx]
        guard isGattConnected else {
            if markFolderWaitingPhone(id: id) { FolderSyncStore.save(folderSyncRules) }
            return FolderSyncOutcome(
                ok: false, status: .waitingPhone, detail: "Waiting for phone (BLE disconnected)",
                output: "", rule: folderSyncRules.first { $0.id == id }
            )
        }

        let rclonePath = Self.locateRclone()
        guard let rclonePath else {
            let msg = "rclone not found (install with: brew install rclone)"
            finishFolderSync(id: id, status: .error, detail: msg, fileCount: nil, bytes: nil)
            return FolderSyncOutcome(ok: false, status: .error, detail: msg, output: "", rule: folderSyncRules.first { $0.id == id })
        }

        // Canonicalize offline-added phone paths once BLE is live.
        if let fs = try? await fsClient() {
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
            if !dryRun {
                finishFolderSync(id: id, status: .error, detail: msg, fileCount: nil, bytes: nil)
            }
            return FolderSyncOutcome(ok: false, status: .error, detail: msg, output: "", rule: folderSyncRules.first { $0.id == id })
        }

        activeFolderSyncId = id
        showFolderSyncBanner(rule: rule, status: .syncing, detail: dryRun ? "Previewing…" : "Syncing (\(reason))…", autoDismiss: false)
        if !dryRun, let idx = folderSyncRules.firstIndex(where: { $0.id == id }) {
            folderSyncRules[idx].lastStatus = .syncing
            folderSyncRules[idx].lastDetail = "Syncing (\(reason))…"
            if rule.applyVisuals {
                FolderSyncVisuals.applyFinderTag(to: rule.macPath, status: .syncing)
            }
        }
        defer { activeFolderSyncId = nil }

        // Reuse any active server (Finder mount or running headless). Only stop
        // on exit if this run started it.
        var startedServer = false
        var webDavURL = storageServer?.loopbackURL
        if webDavURL == nil {
            // One retry covers back-to-back runs while phone FsServer is still tearing down (port == 0).
            for attempt in 0..<2 {
                mountStorage(headless: true)
                let deadline = Date().addingTimeInterval(30)
                while isStorageBusy && Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                if !isStorageBusy, let url = storageServer?.loopbackURL {
                    webDavURL = url
                    startedServer = true
                    break
                }
                guard attempt == 0 else { break }
                try? await Task.sleep(for: .milliseconds(600))
            }
        }
        defer {
            if startedServer, isStorageHeadless {
                unmountStorage()
            }
        }

        guard let url = webDavURL else {
            let msg = storageError ?? "Headless WebDAV server did not start"
            if !dryRun {
                finishFolderSync(id: id, status: .error, detail: msg, fileCount: nil, bytes: nil)
            }
            return FolderSyncOutcome(ok: false, status: .error, detail: msg, output: "", rule: folderSyncRules.first { $0.id == id })
        }

        let effectivePhone = FolderSyncRule.normalizedPhonePath(rule.phonePath)
        let remoteSpec = ":webdav:\(effectivePhone)"
        var args: [String] = []
        switch rule.mode {
        case .bisync where !rule.readOnly:
            args.append(contentsOf: ["bisync", rule.macPath, remoteSpec])
            if resync { args.append("--resync") }
            // rclone default: tolerates normal app/browser chunk rotation while blocking >50% wipes.
            args.append(contentsOf: ["--max-delete", "50"])
        case .pull:
            if rule.readOnly {
                let msg = "Pull skipped: readOnly rules cannot write to Mac"
                if dryRun {
                    showFolderSyncBanner(rule: rule, status: .error, detail: msg, autoDismiss: true)
                } else {
                    finishFolderSync(id: id, status: .error, detail: msg, fileCount: nil, bytes: nil)
                }
                return FolderSyncOutcome(ok: false, status: .error, detail: msg, output: "", rule: rule)
            }
            args.append(contentsOf: ["copy", remoteSpec, rule.macPath])
        case .copy, .bisync:
            args.append(contentsOf: ["copy", rule.macPath, remoteSpec])
        }
        args.append(contentsOf: [
            "--config", "/dev/null",
            "--webdav-url", url,
            "--webdav-vendor", "other",
            "--transfers", "4",
            "--checkers", "4",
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

        appendLog("folder sync · \(rule.displayName) (\(rule.mode.rawValue)\(dryRun ? " dry-run" : ""))")

        // Single automatic retry on missing bisync state or transient failure.
        var runResult = await Self.execRclone(path: rclonePath, arguments: args)
        if !runResult.ok && !dryRun {
            if rule.mode == .bisync, !rule.readOnly, !resync,
               runResult.output.contains("cannot find prior Path") {
                appendLog("folder sync · \(rule.displayName) auto-resyncing missing bisync state")
                var resyncArgs = args
                resyncArgs.append("--resync")
                runResult = await Self.execRclone(path: rclonePath, arguments: resyncArgs)
            } else {
                try? await Task.sleep(for: .seconds(2))
                if isGattConnected {
                    appendLog("folder sync · retrying \(rule.displayName) once")
                    runResult = await Self.execRclone(path: rclonePath, arguments: args)
                }
            }
        }

        let localStats = await Task.detached(priority: .utility) {
            FolderSyncVisuals.countLocalFiles(at: macPath)
        }.value
        if runResult.ok {
            let trimmed = runResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let changeTokens = ["Skipped copy", "Skipped move", "Skipped delete", ": Copied (", ": Deleted", ": Moved ("]
            let changed = !trimmed.isEmpty && changeTokens.contains { trimmed.contains($0) }
            let status: FolderSyncRule.Status = changed ? .synced : .upToDate
            let detail: String
            if dryRun {
                detail = changed ? "Preview: changes pending" : "Preview: up to date"
                showFolderSyncBanner(rule: rule, status: status, detail: detail, autoDismiss: true)
            } else {
                detail = changed ? "Synced \(localStats.count) files" : "Up to date"
                finishFolderSync(id: id, status: status, detail: detail, fileCount: localStats.count, bytes: localStats.bytes)
                appendHeadlessSyncRecord(bytes: changed ? localStats.bytes : 0, folder: rule.displayName, failed: false)
                if reason == "manual" && isHeadlessSyncNotifyEnabled {
                    MacNotificationHub.shared.notifyText(title: "\(rule.displayName)", body: detail)
                }
            }
            return FolderSyncOutcome(ok: true, status: status, detail: detail, output: runResult.output, rule: folderSyncRules.first { $0.id == id })
        } else {
            let shortError: String
            if dryRun, rule.mode == .bisync, !resync,
               runResult.output.contains("cannot find prior Path") {
                shortError = "No bisync baseline yet; re-run with --resync"
            } else {
                let rawError = runResult.output
                    .split(separator: "\n")
                    .map(String.init)
                    .last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                    ?? "rclone exited with code \(runResult.exitCode)"
                shortError = rawError.replacingOccurrences(
                    of: #"^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} [A-Z]+:\s*"#,
                    with: "",
                    options: .regularExpression
                )
            }
            if dryRun {
                showFolderSyncBanner(rule: rule, status: .error, detail: shortError, autoDismiss: true)
            } else {
                finishFolderSync(id: id, status: .error, detail: shortError, fileCount: localStats.count, bytes: localStats.bytes)
                appendHeadlessSyncRecord(bytes: 0, folder: rule.displayName, failed: true)
                if isHeadlessSyncNotifyEnabled {
                    MacNotificationHub.shared.notifyText(title: "\(rule.displayName) sync failed", body: shortError)
                }
            }
            return FolderSyncOutcome(ok: false, status: .error, detail: shortError, output: runResult.output, rule: folderSyncRules.first { $0.id == id })
        }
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
        showFolderSyncBanner(rule: updated, status: status, detail: detail, autoDismiss: true)
    }

    func showFolderSyncBanner(
        rule: FolderSyncRule,
        status: FolderSyncRule.Status,
        detail: String,
        autoDismiss: Bool
    ) {
        folderSyncBannerTask?.cancel()
        folderSyncBanner = FolderSyncBanner(
            ruleId: rule.id,
            name: rule.displayName,
            mode: rule.mode,
            status: status,
            detail: detail,
            fileCount: rule.lastFileCount
        )
        guard autoDismiss else { return }
        let delay: Duration = status == .error ? .seconds(12) : .seconds(6)
        folderSyncBannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.activeFolderSyncId == nil else { return }
            self.folderSyncBanner = nil
        }
    }

    func dismissFolderSyncBanner() {
        folderSyncBannerTask?.cancel()
        folderSyncBannerTask = nil
        folderSyncBanner = nil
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
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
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
    }
}
