import Foundation

extension TransferStore {
    func handleShareManifest(_ count: Int) {
        phoneShareCount = count
        if count == 0 {
            phoneShares = []
            if transfer?.phase == .awaitingAcceptance {
                // The phone dropped the batch before we answered the prompt.
                clearReceiveSlot()
                transfer = nil
            } else if transfer?.direction == .incoming, case .failed? = transfer?.phase {
                // Nothing left on the phone, so the pill's Retry is dead weight.
                Task { @MainActor [weak self] in
                    self?.finishCancelledTransfer(.incoming)
                }
            } else if transfer?.direction == .incoming, transfer?.phase == .progress {
                // The phone emptied the slot while we were still reading: a cancel
                // on that side. The socket error that follows is not a failure.
                shareSlotEmptied = true
            }
            return
        }
        shareSlotEmptied = false
        guard transfer?.isActive != true,
              transfer?.phase != .awaitingAcceptance else {
            if transfer?.isActive == true { deferredShareManifest = true }
            return
        }
        Task { @MainActor in await self.syncPendingShares() }
    }

    /// Reads `GET /share` and either auto-accepts a live batch or asks the user.
    /// A live batch is one shared while the Mac link was up; anything shared
    /// while the Mac was off waits for the pill's accept/reject buttons.
    @MainActor
    func syncPendingShares() async {
        guard link.isGattConnected, !isShareRefreshing else { return }
        isShareRefreshing = true
        defer { isShareRefreshing = false }
        do {
            let fs = try await shareClient()
            let manifest = try await fs.shareManifest()
            phoneShares = manifest.items
            phoneShareCount = manifest.items.count
            guard !manifest.items.isEmpty else {
                transfer = nil
                return
            }
            appendLog("Android shares · \(manifest.items.count) waiting")
            if manifest.isLive && isAutoAcceptSharesEnabled {
                prepareIncoming(manifest.items, batch: manifest.batch, phase: .progress)
                startReceive(manifest.items, batch: pendingReceiveBatch)
            } else {
                prepareIncoming(manifest.items, batch: manifest.batch, phase: .awaitingAcceptance)
                appendLog("share prompt · \(manifest.items.count) waiting from offline send")
            }
        } catch {
            guard phoneShareCount > 0 else { return }
            if transfer == nil {
                transfer = TransferState(
                    direction: .incoming,
                    displayName: phoneShareCount == 1 ? "Incoming share" : "\(phoneShareCount) incoming shares",
                    isFolder: phoneShareCount > 1,
                    itemCount: phoneShareCount,
                    phase: .failed(error.localizedDescription)
                )
            } else {
                failTransfer(error.localizedDescription)
            }
            appendLog("share manifest failed · \(error.localizedDescription)")
        }
    }

    /// One-shot download of every waiting share, used by `adbble://download-shares`.
    @MainActor
    func downloadAllShares() {
        Task { @MainActor in
            await syncPendingShares()
            if transfer?.phase == .awaitingAcceptance {
                acceptPendingShares()
            }
        }
    }

    /// The pill's green accept: download what the prompt is holding.
    @MainActor
    func acceptPendingShares() {
        guard transfer?.phase == .awaitingAcceptance, !pendingReceive.isEmpty else { return }
        transfer?.phase = .progress
        transfer?.completedBytes = 0
        startReceive(pendingReceive, batch: pendingReceiveBatch)
    }

    /// The pill's red reject: drop the batch on the phone and hide it here.
    @MainActor
    func rejectPendingShares() {
        let items = pendingReceive
        clearReceiveSlot()
        transfer = nil
        removeSharesOnPhone(items)
    }

    /// Fires `DELETE /share/<id>` for items the Mac is done with, off the pill's
    /// timeline. A 404 is normal: a finished download already deleted its item.
    @MainActor
    func removeSharesOnPhone(_ items: [PhoneShare]) {
        guard !items.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self, let fs = try? await self.shareClient() else { return }
            for item in items {
                try? await fs.deleteShare(item.id)
            }
            self.phoneShares.removeAll { cached in items.contains { $0.id == cached.id } }
            self.phoneShareCount = self.phoneShares.count
            self.appendLog("dropped \(items.count) share(s) on the phone")
        }
    }

    /// Re-sync a manifest that arrived mid-transfer, once the slot is free.
    @MainActor
    func syncDeferredShareManifestIfNeeded() {
        guard deferredShareManifest else { return }
        deferredShareManifest = false
        guard transfer == nil, phoneShareCount > 0 else { return }
        Task { @MainActor [weak self] in await self?.syncPendingShares() }
    }

    /// Holds an incoming batch for the pill: the prompt and the download that
    /// follows it differ only in phase, so both build the same state here.
    @MainActor
    func prepareIncoming(_ items: [PhoneShare], batch: String?, phase: TransferState.Phase) {
        let isBatch = items.count > 1
        pendingReceive = items
        pendingReceiveBatch = isBatch ? (batch ?? Self.batchFolderName()) : nil
        pendingReceiveFolder = nil
        pendingReceiveURLs = []
        shareSlotEmptied = false
        transfer = TransferState(
            direction: .incoming,
            displayName: pendingReceiveBatch.map(Self.pillTitle(forBatch:))
                ?? TransferStore.safeFileName(items[0].name),
            isFolder: isBatch,
            itemCount: items.count,
            totalBytes: items.reduce(0) { $0 + $1.size },
            phase: phase
        )
    }

    /// Streams every item to `~/Downloads`; a multi-item batch lands in one
    /// human-readable folder instead of loose, hard-to-sort files.
    @MainActor
    func startReceive(_ items: [PhoneShare], batch: String?) {
        guard shareTask == nil else { return }
        startRun(
            direction: .incoming,
            cancelledLog: "share receive cancelled",
            failedLog: "share download failed",
            slotEmptiedLog: "share cancelled on the phone"
        ) { run in
            var folder: URL?
            if let batch {
                if let existing = self.pendingReceiveFolder {
                    folder = existing
                } else {
                    let created = try TransferStore.makeDownloadFolder(batch)
                    folder = created
                    self.pendingReceiveFolder = created
                }
            }
            let fs = try await self.shareClient()
            try self.checkActive(run)
            var done: Int64 = 0
            for item in items {
                try self.checkActive(run)
                let destination = folder.map { TransferStore.uniqueURL(in: $0, name: item.name) }
                    ?? TransferStore.uniqueDownloadURL(item.name)
                let base = done
                let bytes: Int64
                do {
                    bytes = try await fs.downloadShare(item.id, to: destination) { [weak self] received in
                        self?.publishTransferProgress(base + received, run: run)
                    }
                } catch FsError.failed(let code) where code == 404 {
                    // The phone already let this item go (cancel or an earlier
                    // attempt that did finish): skip instead of failing the batch.
                    try self.checkActive(run)
                    self.pendingReceive.removeAll { $0.id == item.id }
                    continue
                }
                do {
                    // Cancelled while this item was landing: never leave it behind.
                    try self.checkActive(run)
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    throw error
                }
                done += bytes
                self.pendingReceiveURLs.append(destination)
                self.pendingReceive.removeAll { $0.id == item.id }
                self.phoneShares.removeAll { $0.id == item.id }
                self.phoneShareCount = self.phoneShares.count
                self.publishTransferProgress(done, run: run)
            }
            try self.checkActive(run)
            // The Finder button reveals the batch folder, or the single file.
            let saved = self.pendingReceiveURLs
            let reveal = folder ?? saved.first
            self.clearReceiveSlot()
            self.completeTransfer(.succeeded, reveal: reveal)
            self.applyReceiveIntent(saved, folder: folder)
            let location = folder?.lastPathComponent ?? items[0].name
            self.appendLog("saved \(location) · \(items.count) file(s) to Downloads")
        }
    }

    /// The idle-sleep path: same wake as the mount, retargeted on the same client.
    @MainActor
    func wakeShareFs() async -> Bool {
        guard link.isGattConnected else { return false }
        do {
            let endpoint = try await ble.fsEndpoint()
            guard endpoint.port > 0 else { return false }
            shareFs?.retarget(ip: endpoint.ip, port: endpoint.port, token: endpoint.token)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Mac -> Android
    /// Drag onto the menu bar, Finder's Share menu, or the extension all end here.
    /// No offline queue: an unreachable Android is one failed pill with Retry.
    @MainActor
    func shareToPhone(_ urls: [URL], reusingBatch: String? = nil, destFolder: String = "/Download") {
        let files = urls.filter { $0.isFileURL }
        guard !files.isEmpty else { appendLog("share ignored · no files"); return }
        guard transfer?.isActive != true else {
            appendLog("share ignored · transfer in progress (\(transfer?.displayName ?? "?"))")
            return
        }
        if reusingBatch == nil, let root = pendingSendRoot {
            // A fresh share replaces an abandoned batch; drop its half folder.
            clearSendSlot()
            if let fs = shareFs {
                Task { try? await fs.delete(root) }
            }
        }
        if reusingBatch == nil {
            pendingSendDest = destFolder
        }
        pendingSendURLs = files
        guard link.isGattConnected else {
            let name = reusingBatch.map(Self.pillTitle(forBatch:)) ?? Self.pillName(for: files)
            transfer = TransferState(
                direction: .outgoing,
                displayName: name,
                isFolder: TransferStore.isFolderSend(files),
                itemCount: files.count,
                phase: .failed("Connect to the Android before sharing")
            )
            appendLog("share blocked · Android not connected")
            return
        }
        startSend(files, batch: reusingBatch, destFolder: pendingSendDest ?? destFolder)
    }
}
