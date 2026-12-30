import Foundation
extension AppModel {
    @MainActor
    func startRun(
        direction: TransferState.Direction,
        cancelledLog: String,
        failedLog: String,
        slotEmptiedLog: String? = nil,
        failureText: (@Sendable (String) -> String)? = nil,
        _ body: @escaping @MainActor @Sendable (UUID) async throws -> Void
    ) {
        transferStore.transferProgressGate.reset()
        transferStore.shareStartedAt = Date()
        let run = UUID()
        transferStore.shareRun = run
        transferStore.shareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.transferStore.shareRun == run {
                    self.transferStore.shareRun = nil
                    self.transferStore.shareTask = nil
                }
            }
            do {
                try await body(run)
            } catch {
                guard self.transferStore.shareRun == run else { return }
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    self.finishCancelledTransfer(direction)
                    self.appendLog(cancelledLog)
                } else if let slotEmptiedLog, self.transferStore.shareSlotEmptied {
                    self.finishCancelledTransfer(direction)
                    self.appendLog(slotEmptiedLog)
                } else {
                    let message = error.localizedDescription
                    self.failTransfer(failureText?(message) ?? message)
                    self.appendLog("\(failedLog) · \(message)")
                }
            }
        }
    }

    // MARK: - Pill actions

    /// Red cancel while bytes move. The run token is dropped first, so the
    /// unwinding task can no longer touch state while this cleans up.
    @MainActor
    func cancelTransfer() {
        guard let current = transferStore.transfer else { return }
        transferStore.shareRun = nil
        transferStore.shareTask?.cancel()
        transferStore.shareTask = nil
        finishCancelledTransfer(current.direction)
    }

    /// Shared exit for a cancel: clear the pill, partial files and phone items.
    /// An outgoing batch folder that only half filled is deleted on the phone.
    @MainActor
    func finishCancelledTransfer(_ direction: TransferState.Direction) {
        transferStore.transferProgressGate.reset()
        transferStore.transfer = nil
        if direction == .incoming {
            discardReceivedFiles()
            let items = transferStore.pendingReceive
            clearReceiveSlot()
            removeSharesOnPhone(items)
        } else {
            let root = transferStore.pendingSendRoot
            clearSendSlot()
            if let root, let fs = transferStore.shareFs {
                Task { try? await fs.delete(root) }
            }
        }
        syncDeferredShareManifestIfNeeded()
    }

    /// Retry the last failed push or pull without asking the user for anything.
    @MainActor
    func retryTransfer() {
        guard let current = transferStore.transfer, current.phase != .progress else { return }
        switch current.direction {
        case .outgoing:
            let urls = transferStore.pendingSendURLs
            guard !urls.isEmpty else {
                // A failed install keeps its URL on the pill: Retry
                // re-installs in place when the sent file is usable,
                // else falls back to the re-upload install.
                if let url = current.installURL,
                   let remotePath = current.installRemotePath,
                   Self.isInstallableRemotePath(remotePath) {
                    installSentAPK(remotePath: remotePath, localURL: url)
                } else {
                    transferStore.transfer = nil
                    if let url = current.installURL {
                        installAPK(url)
                    }
                }
                return
            }
            let batch = transferStore.pendingSendBatch
            let dest = transferStore.pendingSendDest ?? "/Download"
            transferStore.transfer = nil
            shareToPhone(urls, reusingBatch: batch, destFolder: dest)
        case .incoming:
            let items = transferStore.pendingReceive
            guard !items.isEmpty else {
                // The manifest never landed (or was cleared): fetch it again.
                transferStore.transfer = nil
                Task { @MainActor [weak self] in await self?.syncPendingShares() }
                return
            }
            if transferStore.phoneShareCount == 0 {
                // The phone's slot emptied while the error was in flight.
                finishCancelledTransfer(.incoming)
                return
            }
            transferStore.transfer?.phase = .progress
            transferStore.transfer?.itemCount = items.count
            transferStore.transfer?.totalBytes = items.reduce(0) { $0 + $1.size }
            transferStore.transfer?.completedBytes = 0
            startReceive(items, batch: transferStore.pendingReceiveBatch)
        }
    }

    @MainActor
    func dismissTransfer() {
        guard let current = transferStore.transfer else { return }
        switch current.phase {
        case .awaitingAcceptance:
            rejectPendingShares()
        case .progress:
            cancelTransfer()
        case .installing, .succeeded:
            // The install session keeps running detached; its completion
            // no-ops once the pill is gone.
            transferStore.transfer = nil
            syncDeferredShareManifestIfNeeded()
        case .failed:
            switch current.direction {
            case .incoming:
                // Give up on the batch: free the phone slot, keep what landed.
                rejectPendingShares()
            case .outgoing:
                finishCancelledTransfer(.outgoing)
            }
        }
    }

    // MARK: - Pill state

    @MainActor
    func completeTransfer(_ phase: TransferState.Phase, reveal: URL? = nil) {
        guard var state = transferStore.transfer else { return }
        state.phase = phase
        if phase == .succeeded {
            state.completedBytes = state.totalBytes
            state.savedURL = reveal
            transferStore.lastRevealURL = reveal
        }
        transferStore.transfer = state
        guard phase == .succeeded else { return }
        // Install offer lingers a minute (Live Activity same schedule);
        // plain results clear fast.
        scheduleTerminalTransferClear(id: state.id, after: state.installURL != nil ? 60 : 4)
    }

    @MainActor
    func failTransfer(_ message: String) {
        let short = message.contains("GATT service") || message.contains("not connected")
            ? "Android not connected"
            : message
        guard transferStore.transfer != nil else { return }
        transferStore.transfer?.phase = .failed(short)
        // Same resting schedule as the Live Activity's failed card, so a
        // failed transfer never stays stuck after the card closes.
        if let id = transferStore.transfer?.id { scheduleTerminalTransferClear(id: id, after: 60) }
    }

    /// Clears a terminal (succeeded/failed) transfer after `seconds`,
    /// unless a newer transfer or phase replaced it meanwhile.
    @MainActor
    func scheduleTerminalTransferClear(id: UUID, after seconds: TimeInterval) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.transferStore.transfer?.id == id,
                  let phase = self.transferStore.transfer?.phase else { return }
            let isTerminal: Bool = switch phase {
            case .succeeded, .failed: true
            default: false
            }
            guard isTerminal else { return }
            self.transferStore.transfer = nil
            self.syncDeferredShareManifestIfNeeded()
        }
    }

    /// Called from URLSession delegate queues, so it throttles and hops to main.
    nonisolated func publishTransferProgress(_ bytes: Int64, run: UUID) {
        guard transferStore.transferProgressGate.admits() else { return }
        Task { @MainActor [weak self] in
            guard let self, self.transferStore.shareRun == run,
                  var state = self.transferStore.transfer, state.phase == .progress else { return }
            state.completedBytes = max(state.completedBytes, bytes)
            self.transferStore.transfer = state
        }
    }

    // MARK: - Client

    /// Fetches the phone FsServer endpoint, retrying once after 400 ms if port == 0
    /// (covers back-to-back teardown/wake races without falsely reporting missing permission).
    @MainActor
    func resolvedFsEndpoint() async throws -> (ip: String, port: Int, token: String) {
        let first = try await ble.fsEndpoint()
        if first.port > 0 { return first }
        try? await Task.sleep(for: .milliseconds(400))
        let retry = try await ble.fsEndpoint()
        guard retry.port > 0 else { throw FsError.needsPermission }
        return retry
    }

    /// Wakes `FsServer` (CB04 `0x08`) and returns the shared client. One wake
    /// serves the manifest, the prompt and the transfer that follows it.
    @MainActor
    func shareClient() async throws -> PhoneFs {
        let endpoint = try await resolvedFsEndpoint()
        let fs: PhoneFs
        if let existing = transferStore.shareFs {
            existing.retarget(ip: endpoint.ip, port: endpoint.port, token: endpoint.token)
            fs = existing
        } else {
            fs = PhoneFs(ip: endpoint.ip, port: endpoint.port, token: endpoint.token)
            transferStore.shareFs = fs
        }
        fs.onWake = { [weak self] in await self?.wakeShareFs() ?? false }
        return fs
    }

    /// Client for agent `files.*` reads: reuses the mounted `phoneFs` when
    /// storage is mounted (its wake retargets itself), else the share client.
    /// One wake serves the walk; no Finder mount is forced.
    @MainActor
    func fsClient() async throws -> PhoneFs {
        if let phoneFs = storage.phoneFs {
            let endpoint = try await resolvedFsEndpoint()
            phoneFs.retarget(ip: endpoint.ip, port: endpoint.port, token: endpoint.token)
            return phoneFs
        }
        return try await shareClient()
    }

    @MainActor
    func discardReceivedFiles() {
        let files = transferStore.pendingReceiveURLs
        let folder = transferStore.pendingReceiveFolder
        transferStore.pendingReceiveURLs = []
        transferStore.pendingReceiveFolder = nil
        guard !files.isEmpty || folder != nil else { return }
        Task.detached(priority: .utility) {
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
            if let folder {
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    func clearSendSlot() {
        transferStore.pendingSendURLs = []
        transferStore.pendingSendRoot = nil
        transferStore.pendingSendBatch = nil
        transferStore.pendingSendDest = nil
    }

    func clearReceiveSlot() {
        transferStore.pendingReceive = []
        transferStore.pendingReceiveBatch = nil
        transferStore.pendingReceiveFolder = nil
        transferStore.pendingReceiveURLs = []
    }

    /// Share extension hand-off: `adbble://share?paths=<base64 JSON [String]>`.
    /// The extension is sandboxed, so paths travel in the URL instead of a file.
    @MainActor
    func ingestShareURL(_ url: URL) {
        guard let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "paths" })?.value,
              let data = Data(base64Encoded: raw),
              let paths = (try? JSONSerialization.jsonObject(with: data)) as? [String]
        else { return }
        let urls = paths
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else { return }
        shareToPhone(urls)
    }

    // MARK: - Naming

    /// Human-readable container name for a multi-item send, so neither side
    /// produces loose files with generated names.
    /// `<adjective>_<noun>_<timestamp>`: a memorable, filesystem-safe batch
    /// folder name instead of a generic "Shared …" prefix.
    static func batchFolderName(now: Date = Date(), words: (String, String)? = nil) -> String {
        let picked = words ?? (
            batchAdjectives.randomElement() ?? "calm",
            batchNouns.randomElement() ?? "harbor"
        )
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return "\(picked.0)_\(picked.1)_\(formatter.string(from: now))"
    }

    static func pillName(for urls: [URL]) -> String {
        guard urls.count == 1, let url = urls.first else {
            return pillTitle(forBatch: batchFolderName())
        }
        if isFolderSend(urls) { return url.lastPathComponent }
        return safeShareName(url)
    }

    /// The pill only has room for the two words; the folder keeps the timestamp.
    static func pillTitle(forBatch name: String) -> String {
        let parts = name.split(separator: "_", omittingEmptySubsequences: true)
        guard parts.count >= 3 else { return name }
        return parts.prefix(2).joined(separator: "_")
    }

}
