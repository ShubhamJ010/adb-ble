import Foundation
extension AppModel {
    func handleShareManifest(_ count: Int) {
        transferStore.phoneShareCount = count
        if count == 0 {
            transferStore.phoneShares = []
            if transferStore.transfer?.phase == .awaitingAcceptance {
                // The phone dropped the batch before we answered the prompt.
                clearReceiveSlot()
                transferStore.transfer = nil
            } else if transferStore.transfer?.direction == .incoming, case .failed? = transferStore.transfer?.phase {
                // Nothing left on the phone, so the pill's Retry is dead weight.
                Task { @MainActor [weak self] in
                    self?.finishCancelledTransfer(.incoming)
                }
            } else if transferStore.transfer?.direction == .incoming, transferStore.transfer?.phase == .progress {
                // The phone emptied the slot while we were still reading: a cancel
                // on that side. The socket error that follows is not a failure.
                transferStore.shareSlotEmptied = true
            }
            return
        }
        transferStore.shareSlotEmptied = false
        guard transferStore.transfer?.isActive != true,
              transferStore.transfer?.phase != .awaitingAcceptance else {
            if transferStore.transfer?.isActive == true { transferStore.deferredShareManifest = true }
            return
        }
        Task { @MainActor in await self.syncPendingShares() }
    }

    /// Reads `GET /share` and either auto-accepts a live batch or asks the user.
    /// A live batch is one shared while the Mac link was up; anything shared
    /// while the Mac was off waits for the pill's accept/reject buttons.
    @MainActor
    func syncPendingShares() async {
        guard link.isGattConnected, !transferStore.isShareRefreshing else { return }
        transferStore.isShareRefreshing = true
        defer { transferStore.isShareRefreshing = false }
        do {
            let fs = try await shareClient()
            let manifest = try await fs.shareManifest()
            transferStore.phoneShares = manifest.items
            transferStore.phoneShareCount = manifest.items.count
            guard !manifest.items.isEmpty else {
                transferStore.transfer = nil
                return
            }
            appendLog("Android shares · \(manifest.items.count) waiting")
            if manifest.isLive && isAutoAcceptSharesEnabled {
                prepareIncoming(manifest.items, batch: manifest.batch, phase: .progress)
                startReceive(manifest.items, batch: transferStore.pendingReceiveBatch)
            } else {
                prepareIncoming(manifest.items, batch: manifest.batch, phase: .awaitingAcceptance)
                appendLog("share prompt · \(manifest.items.count) waiting from offline send")
            }
        } catch {
            guard transferStore.phoneShareCount > 0 else { return }
            if transferStore.transfer == nil {
                transferStore.transfer = TransferState(
                    direction: .incoming,
                    displayName: transferStore.phoneShareCount == 1 ? "Incoming share" : "\(transferStore.phoneShareCount) incoming shares",
                    isFolder: transferStore.phoneShareCount > 1,
                    itemCount: transferStore.phoneShareCount,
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
            if transferStore.transfer?.phase == .awaitingAcceptance {
                acceptPendingShares()
            }
        }
    }

    /// The pill's green accept: download what the prompt is holding.
    @MainActor
    func acceptPendingShares() {
        guard transferStore.transfer?.phase == .awaitingAcceptance, !transferStore.pendingReceive.isEmpty else { return }
        transferStore.transfer?.phase = .progress
        transferStore.transfer?.completedBytes = 0
        startReceive(transferStore.pendingReceive, batch: transferStore.pendingReceiveBatch)
    }

    /// The pill's red reject: drop the batch on the phone and hide it here.
    @MainActor
    func rejectPendingShares() {
        let items = transferStore.pendingReceive
        clearReceiveSlot()
        transferStore.transfer = nil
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
            self.transferStore.phoneShares.removeAll { cached in items.contains { $0.id == cached.id } }
            self.transferStore.phoneShareCount = self.transferStore.phoneShares.count
            self.appendLog("dropped \(items.count) share(s) on the phone")
        }
    }

    /// Re-sync a manifest that arrived mid-transfer, once the slot is free.
    @MainActor
    func syncDeferredShareManifestIfNeeded() {
        guard transferStore.deferredShareManifest else { return }
        transferStore.deferredShareManifest = false
        guard transferStore.transfer == nil, transferStore.phoneShareCount > 0 else { return }
        Task { @MainActor [weak self] in await self?.syncPendingShares() }
    }

    /// Holds an incoming batch for the pill: the prompt and the download that
    /// follows it differ only in phase, so both build the same state here.
    @MainActor
    func prepareIncoming(_ items: [PhoneShare], batch: String?, phase: TransferState.Phase) {
        let isBatch = items.count > 1
        transferStore.pendingReceive = items
        transferStore.pendingReceiveBatch = isBatch ? (batch ?? Self.batchFolderName()) : nil
        transferStore.pendingReceiveFolder = nil
        transferStore.pendingReceiveURLs = []
        transferStore.shareSlotEmptied = false
        transferStore.transfer = TransferState(
            direction: .incoming,
            displayName: transferStore.pendingReceiveBatch.map(Self.pillTitle(forBatch:))
                ?? Self.safeFileName(items[0].name),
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
        guard transferStore.shareTask == nil else { return }
        startRun(
            direction: .incoming,
            cancelledLog: "share receive cancelled",
            failedLog: "share download failed",
            slotEmptiedLog: "share cancelled on the phone"
        ) { run in
            var folder: URL?
            if let batch {
                if let existing = self.transferStore.pendingReceiveFolder {
                    folder = existing
                } else {
                    let created = try Self.makeDownloadFolder(batch)
                    folder = created
                    self.transferStore.pendingReceiveFolder = created
                }
            }
            let fs = try await self.shareClient()
            try self.checkActive(run)
            var done: Int64 = 0
            for item in items {
                try self.checkActive(run)
                let destination = folder.map { Self.uniqueURL(in: $0, name: item.name) }
                    ?? Self.uniqueDownloadURL(item.name)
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
                    self.transferStore.pendingReceive.removeAll { $0.id == item.id }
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
                self.transferStore.pendingReceiveURLs.append(destination)
                self.transferStore.pendingReceive.removeAll { $0.id == item.id }
                self.transferStore.phoneShares.removeAll { $0.id == item.id }
                self.transferStore.phoneShareCount = self.transferStore.phoneShares.count
                self.publishTransferProgress(done, run: run)
            }
            try self.checkActive(run)
            // The Finder button reveals the batch folder, or the single file.
            let saved = self.transferStore.pendingReceiveURLs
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
            transferStore.shareFs?.retarget(ip: endpoint.ip, port: endpoint.port, token: endpoint.token)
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
        guard transferStore.transfer?.isActive != true else {
            appendLog("share ignored · transfer in progress (\(transferStore.transfer?.displayName ?? "?"))")
            return
        }
        if reusingBatch == nil, let root = transferStore.pendingSendRoot {
            // A fresh share replaces an abandoned batch; drop its half folder.
            clearSendSlot()
            if let fs = transferStore.shareFs {
                Task { try? await fs.delete(root) }
            }
        }
        if reusingBatch == nil {
            transferStore.pendingSendDest = destFolder
        }
        transferStore.pendingSendURLs = files
        guard link.isGattConnected else {
            let name = reusingBatch.map(Self.pillTitle(forBatch:)) ?? Self.pillName(for: files)
            transferStore.transfer = TransferState(
                direction: .outgoing,
                displayName: name,
                isFolder: Self.isFolderSend(files),
                itemCount: files.count,
                phase: .failed("Connect to the Android before sharing")
            )
            appendLog("share blocked · Android not connected")
            return
        }
        startSend(files, batch: reusingBatch, destFolder: transferStore.pendingSendDest ?? destFolder)
    }

}
