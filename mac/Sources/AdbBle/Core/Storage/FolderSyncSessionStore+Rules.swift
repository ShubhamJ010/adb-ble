import Foundation

extension FolderSyncSessionStore {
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
        guard link.isGattConnected, let nextDate = FolderSyncRule.nextDueDate(for: folderSyncRules) else {
            return
        }
        let delay = max(1, nextDate.timeIntervalSinceNow)
        folderSyncWakeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.link.isGattConnected else { return }
            self.triggerDueFolderSyncs(reason: "schedule")
        }
    }

    func triggerOnConnectFolderSyncs() {
        guard !folderSyncRules.isEmpty else { return }
        folderSyncConnectTask?.cancel()
        folderSyncConnectTask = Task { @MainActor [weak self] in
            // Let BLE + phone Wi-Fi settle before hitting FsServer.
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.link.isGattConnected else { return }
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
        if !link.isGattConnected {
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
    func markFolderWaitingPhone(id: String) -> Bool {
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

    func dismissFolderSyncBatch() {
        folderSyncBannerTask?.cancel()
        folderSyncBannerTask = nil
        folderSyncBatch = nil
    }
}
