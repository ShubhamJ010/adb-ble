import AppKit
import UniformTypeIdentifiers

extension AppModel {
    // MARK: - Android -> Mac

    /// CB04 `0x0A` landed: the Android's single slot has this many files.
    func handleShareManifest(_ count: Int) {
        phoneShareCount = count
        if count == 0 {
            phoneShares = []
            if transfer?.phase == .awaitingAcceptance {
                // The phone dropped the batch before we answered the prompt.
                pendingReceive = []
                pendingReceiveBatch = nil
                pendingReceiveFolder = nil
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
              transfer?.phase != .awaitingAcceptance else { return }
        Task { @MainActor in await self.syncPendingShares() }
    }

    /// Reads `GET /share` and either auto-accepts a live batch or asks the user.
    /// A live batch is one shared while the Mac link was up; anything shared
    /// while the Mac was off waits for the pill's accept/reject buttons.
    @MainActor
    func syncPendingShares() async {
        guard isGattConnected, !isShareRefreshing else { return }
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
                receiveShares(manifest.items, batch: manifest.batch)
            } else {
                promptForShares(manifest)
            }
        } catch {
            guard phoneShareCount > 0 else { return }
            if transfer == nil {
                transfer = TransferState(
                    direction: .incoming,
                    displayName: phoneShareCount == 1 ? "Incoming share" : "\(phoneShareCount) incoming shares",
                    isFolder: phoneShareCount > 1,
                    itemCount: phoneShareCount,
                    totalBytes: 0,
                    completedBytes: 0,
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

    @MainActor
    private func promptForShares(_ manifest: ShareManifest) {
        prepareIncoming(manifest.items, batch: manifest.batch, phase: .awaitingAcceptance)
        appendLog("share prompt · \(manifest.items.count) waiting from offline send")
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
        pendingReceive = []
        pendingReceiveBatch = nil
        pendingReceiveFolder = nil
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

    @MainActor
    private func receiveShares(_ items: [PhoneShare], batch: String?) {
        prepareIncoming(items, batch: batch, phase: .progress)
        startReceive(items, batch: pendingReceiveBatch)
    }

    /// Holds an incoming batch for the pill: the prompt and the download that
    /// follows it differ only in phase, so both build the same state here.
    @MainActor
    private func prepareIncoming(_ items: [PhoneShare], batch: String?, phase: TransferState.Phase) {
        let isBatch = items.count > 1
        pendingReceive = items
        pendingReceiveBatch = isBatch ? (batch ?? Self.batchFolderName()) : nil
        pendingReceiveFolder = nil
        pendingReceiveURLs = []
        shareSlotEmptied = false
        transfer = TransferState(
            direction: .incoming,
            displayName: pendingReceiveBatch.map(Self.pillTitle(forBatch:))
                ?? Self.safeFileName(items[0].name),
            isFolder: isBatch,
            itemCount: items.count,
            totalBytes: items.reduce(0) { $0 + $1.size },
            completedBytes: 0,
            phase: phase
        )
    }

    /// Streams every item to `~/Downloads`; a multi-item batch lands in one
    /// human-readable folder instead of loose, hard-to-sort files.
    @MainActor
    private func startReceive(_ items: [PhoneShare], batch: String?) {
        guard shareTask == nil else { return }
        var folder: URL?
        transferProgressGate.reset()
        let run = UUID()
        shareRun = run
        shareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.shareRun == run {
                    self.shareRun = nil
                    self.shareTask = nil
                }
            }
            var done: Int64 = 0
            do {
                if let batch {
                    if let existing = self.pendingReceiveFolder {
                        folder = existing
                    } else {
                        let created = try Self.makeDownloadFolder(batch)
                        folder = created
                        self.pendingReceiveFolder = created
                    }
                }
                let fs = try await self.shareClient()
                guard self.shareRun == run else { return }
                for item in items {
                    try Task.checkCancellation()
                    let destination = folder.map { Self.uniqueFileURL(in: $0, name: item.name) }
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
                        guard self.shareRun == run else { return }
                        self.pendingReceive.removeAll { $0.id == item.id }
                        continue
                    }
                    guard self.shareRun == run else {
                        // Cancelled while this item was landing: never leave it behind.
                        try? FileManager.default.removeItem(at: destination)
                        return
                    }
                    done += bytes
                    self.pendingReceiveURLs.append(destination)
                    self.pendingReceive.removeAll { $0.id == item.id }
                    self.phoneShares.removeAll { $0.id == item.id }
                    self.phoneShareCount = self.phoneShares.count
                    self.publishTransferProgress(done, run: run)
                }
                guard self.shareRun == run else { return }
                // The Finder button reveals the batch folder, or the single file.
                let reveal = folder ?? self.pendingReceiveURLs.first
                let saved = self.pendingReceiveURLs
                self.pendingReceive = []
                self.pendingReceiveBatch = nil
                self.pendingReceiveFolder = nil
                self.pendingReceiveURLs = []
                self.completeTransfer(.succeeded, reveal: reveal)
                self.applyReceiveIntent(saved, folder: folder)
                let location = folder?.lastPathComponent ?? items[0].name
                self.appendLog("saved \(location) · \(items.count) file(s) to Downloads")
            } catch {
                guard self.shareRun == run else { return }
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    self.finishCancelledTransfer(.incoming)
                    self.appendLog("share receive cancelled")
                } else if self.shareSlotEmptied {
                    self.finishCancelledTransfer(.incoming)
                    self.appendLog("share cancelled on the phone")
                } else {
                    self.failTransfer(error.localizedDescription)
                    self.appendLog("share download failed · \(error.localizedDescription)")
                }
            }
        }
    }

    /// The idle-sleep path: same wake as the mount, retargeted on the same client.
    @MainActor
    func wakeShareFs() async -> Bool {
        guard isGattConnected else { return false }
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
        guard !files.isEmpty else { return }
        guard transfer?.isActive != true else { return }
        if reusingBatch == nil, let root = pendingSendRoot {
            // A fresh share replaces an abandoned batch; drop its half folder.
            pendingSendRoot = nil
            pendingSendBatch = nil
            pendingSendDest = nil
            if let fs = shareFs {
                Task { try? await fs.delete(root) }
            }
        }
        if reusingBatch == nil {
            pendingSendDest = destFolder
        }
        pendingSendURLs = files
        guard isGattConnected else {
            let name = reusingBatch.map(Self.pillTitle(forBatch:)) ?? Self.pillName(for: files)
            transfer = TransferState(
                direction: .outgoing,
                displayName: name,
                isFolder: Self.isFolderSend(files),
                itemCount: files.count,
                totalBytes: 0,
                completedBytes: 0,
                phase: .failed("Connect to the Android before sharing")
            )
            appendLog("share blocked · Android not connected")
            return
        }
        startSend(files, batch: reusingBatch, destFolder: pendingSendDest ?? destFolder)
    }

    @MainActor
    private func startSend(_ urls: [URL], batch existingBatch: String? = nil, destFolder: String = "/Download") {
        let batch = urls.count > 1 ? (existingBatch ?? Self.batchFolderName()) : nil
        pendingSendBatch = batch
        let isFolder = Self.isFolderSend(urls)
        transfer = TransferState(
            direction: .outgoing,
            displayName: batch.map(Self.pillTitle(forBatch:)) ?? Self.pillName(for: urls),
            isFolder: isFolder,
            itemCount: urls.count,
            totalBytes: 0,
            completedBytes: 0,
            phase: .progress
        )
        transferProgressGate.reset()
        shareStartedAt = Date()
        pendingSendRoot = nil
        let run = UUID()
        shareRun = run
        shareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.shareRun == run {
                    self.shareRun = nil
                    self.shareTask = nil
                }
            }
            do {
                let total = await Self.totalByteCount(urls)
                guard self.shareRun == run else { return }
                self.transfer?.totalBytes = total
                let fs = try await self.shareClient()
                guard self.shareRun == run else { return }
                for level in Self.pathLevels(destFolder) {
                    try await fs.ensureCollection(level)
                }
                guard self.shareRun == run else { return }
                let root: String
                if let batch {
                    root = "\(destFolder)/\(Self.safeFileName(batch))"
                    try await fs.ensureCollection(root)
                    guard self.shareRun == run else { return }
                    self.pendingSendRoot = root
                } else {
                    root = destFolder
                }
                var done: Int64 = 0
                for url in urls {
                    try Task.checkCancellation()
                    done += try await self.upload(url, into: root, fs: fs, base: done, run: run)
                    guard self.shareRun == run else { return }
                    self.publishTransferProgress(done, run: run)
                }
                guard self.shareRun == run else { return }
                self.pendingSendURLs = []
                self.pendingSendRoot = nil
                self.pendingSendBatch = nil
                self.pendingSendDest = nil
                // A sent file still exists here: reveal the source in Finder.
                self.completeTransfer(.succeeded, reveal: urls.first)
                // An `.apk` is meant to be installed on the phone, not hunted
                // for in Files later, so the pill offers the install directly.
                if self.isInstallSharedApksEnabled, urls.count == 1,
                   urls[0].pathExtension.lowercased() == "apk" {
                    self.transfer?.installURL = urls[0]
                }
                let seconds = max(0.001, Date().timeIntervalSince(self.shareStartedAt))
                self.appendLog(String(
                    format: "%@ → Android · %.1f MB in %.1fs (%.1f MB/s)",
                    self.transfer?.displayName ?? "share",
                    Double(done) / 1_000_000,
                    seconds,
                    Double(done) / seconds / 1_000_000
                ))
            } catch {
                guard self.shareRun == run else { return }
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    if let root = self.pendingSendRoot, let fs = self.shareFs {
                        try? await fs.delete(root)
                    }
                    self.pendingSendRoot = nil
                    self.finishCancelledTransfer(.outgoing)
                    self.appendLog("share send cancelled")
                } else {
                    self.failTransfer(error.localizedDescription)
                    self.appendLog("share failed · \(error.localizedDescription)")
                }
            }
        }
    }

    /// Files go up as one `PUT /fs/raw`; folders mirror their tree with `mkdir`
    /// plus the same PUT, which is all `FsServer` needs (ADR-008).
    private func upload(
        _ url: URL,
        into parent: String,
        fs: PhoneFs,
        base: Int64,
        run: UUID,
        share: Bool = true,
        remoteName: String? = nil
    ) async throws -> Int64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        let values = try url.resourceValues(forKeys: keys)
        let destination = "\(parent)/\(remoteName ?? Self.safeShareName(url))"
        if values.isDirectory == true, values.isSymbolicLink != true {
            try await fs.ensureCollection(destination)
            let children = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: Array(keys),
                options: []
            )
            var total: Int64 = 0
            for child in children {
                total += try await upload(child, into: destination, fs: fs, base: base + total, run: run, share: share)
            }
            return total
        }
        // Resume: the phone keeps the `.part` bytes of a dropped upload and
        // reports them in stat, so a retry sends only the tail.
        var resumeFrom: Int64 = 0
        let knownSize = Int64(values.fileSize ?? 0)
        if share, knownSize > 0,
           let stat = try? await fs.stat(destination),
           stat.partSize > 0, stat.partSize < knownSize {
            resumeFrom = stat.partSize
            appendLog("resuming \(url.lastPathComponent) at \(resumeFrom) bytes")
        }
        try await fs.write(destination, fromFile: url, share: share, resumeFrom: resumeFrom) { [weak self] sent in
            self?.publishTransferProgress(base + sent, run: run)
        }
        return knownSize
    }

    // MARK: - Receive intent

    /// Intent-aware receive: a single image also goes to this Mac's clipboard
    /// and a single PDF opens in Quick Look, so the file is usable at once.
    /// Everything still lands in Downloads, so nothing is hidden or moved.
    @MainActor
    private func applyReceiveIntent(_ files: [URL], folder: URL?) {
        guard folder == nil, files.count == 1, let file = files.first else { return }
        let type = try? file.resourceValues(forKeys: [.contentTypeKey]).contentType
        if isCopyReceivedImagesEnabled, type?.conforms(to: .image) == true {
            if copyImageToPasteboard(file) {
                appendLog("copied \(file.lastPathComponent) to the clipboard")
            }
        }
        if isPreviewReceivedPDFsEnabled, type?.conforms(to: .pdf) == true {
            QuickLookPreview.present(file)
            appendLog("previewing \(file.lastPathComponent)")
        }
    }

    @MainActor
    private func copyImageToPasteboard(_ url: URL) -> Bool {
        guard let image = NSImage(contentsOf: url) else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.writeObjects([image]) else { return false }
        ble.markLocalPasteboardChange()
        return true
    }

    // MARK: - Install

    /// The pill's Install action: the same transfer-layer install as a Finder
    /// double-click (re-uploads to /Download, then CB04 0x0B installs it).
    @MainActor
    func installSharedAPK() {
        guard let url = transfer?.installURL else { return }
        transfer?.installURL = nil
        installAPK(url)
    }

    /// Installs an APK file (Finder double-click, or the share pill above)
    /// over the transfer layer: pill shows Sending % for the PUT, then
    /// Installing… for the phone-side `pm install`, then the usual
    /// succeeded/failed capsule. The phone app is replaced in place.
    @MainActor
    func installAPK(_ url: URL) {
        guard transfer?.isActive != true else {
            appendLog("install blocked · transfer in progress")
            return
        }
        let name = url.lastPathComponent
        // A Play base APK whose config splits are not in this file can never
        // install (INSTALL_FAILED_MISSING_SPLIT): fail in the pill at once
        // instead of after a full on-demand ADB round-trip.
        if let metadata = try? ApkMetadata.read(url: url),
           let required = metadata.requiredSplitTypes, !required.isEmpty,
           required.contains("__abi"), metadata.architectures.isEmpty {
            transfer = TransferState(
                direction: .outgoing,
                displayName: name,
                isFolder: false,
                itemCount: 1,
                totalBytes: 0,
                completedBytes: 0,
                phase: .failed("Split APK · base file only, splits missing"),
                installURL: url
            )
            appendLog("install blocked · \(name) requires splits (\(required)) but ships no native libs; install the full bundle")
            return
        }
        // Transfer-layer install: PUT the APK to /Download over the share
        // engine (pill shows Sending %), then CB04 0x0B makes the Android
        // `pm install` it via Shizuku (pill shows Installing…). No adb
        // transport at any point, so a dozing phone still installs.
        transfer = TransferState(
            direction: .outgoing,
            displayName: name,
            isFolder: false,
            itemCount: 1,
            totalBytes: 0,
            completedBytes: 0,
            phase: .progress,
            // Kept only so a failed pill's Retry can re-run this install;
            // cleared on success, before the chip renders.
            installURL: url
        )
        appendLog("installing \(name) on the Android…")
        transferProgressGate.reset()
        shareStartedAt = Date()
        let run = UUID()
        shareRun = run
        shareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.shareRun == run {
                    self.shareRun = nil
                    self.shareTask = nil
                }
            }
            do {
                let total = await Self.totalByteCount([url])
                guard self.shareRun == run else { return }
                self.transfer?.totalBytes = total
                let fs = try await self.shareClient()
                guard self.shareRun == run else { return }
                for level in Self.pathLevels("/Download") {
                    try await fs.ensureCollection(level)
                    guard self.shareRun == run else { return }
                }
                let tempName = "adbble-install-\(UUID().uuidString.prefix(8)).apk"
                _ = try await self.upload(
                    url,
                    into: "/Download",
                    fs: fs,
                    base: 0,
                    run: run,
                    share: false,
                    remoteName: tempName
                )
                guard self.shareRun == run else { return }
                self.transfer?.phase = .installing
                _ = try await self.ble.installApkAtPath("Download/\(tempName)")
                guard self.shareRun == run else { return }
                self.appendLog("installed \(name) on the Android")
                self.transfer?.installURL = nil
                self.completeTransfer(.succeeded, reveal: url)
            } catch {
                guard self.shareRun == run else { return }
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    self.finishCancelledTransfer(.outgoing)
                    self.appendLog("install cancelled")
                } else {
                    self.failTransfer("Install failed · \(error.localizedDescription)")
                    self.appendLog("APK install failed · \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Pill actions

    /// Red cancel while bytes move. The run token is dropped first, so the
    /// unwinding task can no longer touch state while this cleans up.
    @MainActor
    func cancelTransfer() {
        guard let current = transfer else { return }
        shareRun = nil
        shareTask?.cancel()
        shareTask = nil
        if current.direction == .outgoing, let root = pendingSendRoot, let fs = shareFs {
            Task { try? await fs.delete(root) }
        }
        pendingSendRoot = nil
        finishCancelledTransfer(current.direction)
    }

    /// Shared exit for a cancel: clear the pill, partial files and phone items.
    @MainActor
    private func finishCancelledTransfer(_ direction: TransferState.Direction) {
        transferProgressGate.reset()
        transfer = nil
        if direction == .incoming {
            discardReceivedFiles()
            let items = pendingReceive
            pendingReceive = []
            pendingReceiveBatch = nil
            pendingReceiveFolder = nil
            removeSharesOnPhone(items)
        } else {
            pendingSendURLs = []
            pendingSendRoot = nil
            pendingSendBatch = nil
            pendingSendDest = nil
        }
    }

    /// Retry the last failed push or pull without asking the user for anything.
    @MainActor
    func retryTransfer() {
        guard let current = transfer, current.phase != .progress else { return }
        switch current.direction {
        case .outgoing:
            let urls = pendingSendURLs
            guard !urls.isEmpty else {
                // A failed install keeps its URL on the pill: Retry re-installs.
                if let url = current.installURL {
                    transfer = nil
                    installAPK(url)
                } else {
                    transfer = nil
                }
                return
            }
            let batch = pendingSendBatch
            let dest = pendingSendDest ?? "/Download"
            transfer = nil
            shareToPhone(urls, reusingBatch: batch, destFolder: dest)
        case .incoming:
            let items = pendingReceive
            guard !items.isEmpty else {
                // The manifest never landed (or was cleared): fetch it again.
                transfer = nil
                Task { @MainActor [weak self] in await self?.syncPendingShares() }
                return
            }
            if phoneShareCount == 0 {
                // The phone's slot emptied while the error was in flight.
                finishCancelledTransfer(.incoming)
                return
            }
            transfer?.phase = .progress
            transfer?.itemCount = items.count
            transfer?.totalBytes = items.reduce(0) { $0 + $1.size }
            transfer?.completedBytes = 0
            startReceive(items, batch: pendingReceiveBatch)
        }
    }

    @MainActor
    func dismissTransfer() {
        guard let current = transfer else { return }
        switch current.phase {
        case .awaitingAcceptance:
            rejectPendingShares()
        case .progress:
            cancelTransfer()
        case .installing:
            // The ADB session keeps running detached; its completion no-ops
            // once the pill is gone.
            transfer = nil
        case .succeeded:
            transfer = nil
        case .failed:
            switch current.direction {
            case .incoming:
                // Give up on the batch: free the phone slot, keep what landed.
                rejectPendingShares()
            case .outgoing:
                if let root = pendingSendRoot, let fs = shareFs {
                    Task { try? await fs.delete(root) }
                }
                pendingSendRoot = nil
                pendingSendBatch = nil
                pendingSendDest = nil
                pendingSendURLs = []
                transfer = nil
            }
        }
    }

    // MARK: - Pill state

    @MainActor
    private func completeTransfer(_ phase: TransferState.Phase, reveal: URL? = nil) {
        guard var state = transfer else { return }
        state.phase = phase
        if phase == .succeeded {
            state.completedBytes = state.totalBytes
            state.savedURL = reveal
            lastRevealURL = reveal
        }
        transfer = state
        guard phase == .succeeded else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, self.transfer?.id == state.id,
                  self.transfer?.phase == .succeeded,
                  self.transfer?.installURL == nil else { return }
            self.transfer = nil
        }
    }

    @MainActor
    private func failTransfer(_ message: String) {
        transfer?.phase = .failed(message)
    }

    /// Called from URLSession delegate queues, so it throttles and hops to main.
    nonisolated func publishTransferProgress(_ bytes: Int64, run: UUID) {
        guard transferProgressGate.admits() else { return }
        Task { @MainActor [weak self] in
            guard let self, self.shareRun == run,
                  var state = self.transfer, state.phase == .progress else { return }
            state.completedBytes = max(state.completedBytes, bytes)
            self.transfer = state
        }
    }

    // MARK: - Client

    /// Wakes `FsServer` (CB04 `0x08`) and returns the shared client. One wake
    /// serves the manifest, the prompt and the transfer that follows it.
    @MainActor
    private func shareClient() async throws -> PhoneFs {
        let endpoint = try await ble.fsEndpoint()
        guard endpoint.port > 0 else { throw FsError.needsPermission }
        let fs: PhoneFs
        if let existing = shareFs {
            existing.retarget(ip: endpoint.ip, port: endpoint.port, token: endpoint.token)
            fs = existing
        } else {
            fs = PhoneFs(ip: endpoint.ip, port: endpoint.port, token: endpoint.token)
            shareFs = fs
        }
        fs.onWake = { [weak self] in await self?.wakeShareFs() ?? false }
        return fs
    }

    /// Client for agent `files.*` reads: reuses the mounted `phoneFs` when
    /// storage is mounted (its wake retargets itself), else the share client.
    /// One wake serves the walk; no Finder mount is forced.
    @MainActor
    func fsClient() async throws -> PhoneFs {
        if let phoneFs {
            let endpoint = try await ble.fsEndpoint()
            guard endpoint.port > 0 else { throw FsError.needsPermission }
            phoneFs.retarget(ip: endpoint.ip, port: endpoint.port, token: endpoint.token)
            return phoneFs
        }
        return try await shareClient()
    }

    @MainActor
    private func discardReceivedFiles() {
        let files = pendingReceiveURLs
        let folder = pendingReceiveFolder
        pendingReceiveURLs = []
        pendingReceiveFolder = nil
        pendingReceiveBatch = nil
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

    private static let batchAdjectives = [
        "amber", "brisk", "calm", "clever", "coral", "crisp", "dusky", "eager",
        "fleet", "gentle", "golden", "hazel", "ivory", "jolly", "lunar", "mellow",
        "misty", "nimble", "opal", "placid", "quick", "quiet", "rapid", "rosy",
        "sable", "silent", "silver", "sunny", "swift", "tidy", "velvet", "witty"
    ]

    private static let batchNouns = [
        "atlas", "beacon", "cedar", "comet", "cove", "delta", "ember", "falcon",
        "fern", "glade", "harbor", "heron", "island", "juniper", "kite", "lagoon",
        "lantern", "maple", "marble", "meadow", "nebula", "otter", "pebble", "pine",
        "quartz", "raven", "river", "sparrow", "summit", "thunder", "willow", "zephyr"
    ]

    /// The pill's one-line name for a send with no batch folder yet: the item's
    /// own name, or two fresh batch words when several items share at once.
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

    static func isFolderSend(_ urls: [URL]) -> Bool {
        guard urls.count == 1, let url = urls.first else { return urls.count > 1 }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    /// Sums every leaf file so the pill's progress bar has a denominator.
    static func totalByteCount(_ urls: [URL]) async -> Int64 {
        await Task.detached(priority: .utility) {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
            var total: Int64 = 0
            for url in urls {
                let values = try? url.resourceValues(forKeys: keys)
                if values?.isDirectory == true {
                    guard let walk = FileManager.default.enumerator(
                        at: url,
                        includingPropertiesForKeys: Array(keys),
                        options: []
                    ) else { continue }
                    while let child = walk.nextObject() as? URL {
                        let childValues = try? child.resourceValues(forKeys: keys)
                        if childValues?.isRegularFile == true {
                            total += Int64(childValues?.fileSize ?? 0)
                        }
                    }
                } else {
                    total += Int64(values?.fileSize ?? 0)
                }
            }
            return total
        }.value
    }

    /// Every parent prefix of a phone folder path, shallow first, so
    /// `ensureCollection` (single-level mkdir) can build nested dests.
    static func pathLevels(_ path: String) -> [String] {
        var levels: [String] = []
        var current = ""
        for part in path.split(separator: "/") {
            current += "/" + part
            levels.append(current)
        }
        return levels.isEmpty ? ["/"] : levels
    }

    /// A single safe path component; never lets a share escape `/Download`.
    static func safeShareName(_ url: URL) -> String {
        safeFileName(url.lastPathComponent)
    }

    static func safeFileName(_ raw: String) -> String {
        var name = (raw as NSString).lastPathComponent
        if name.isEmpty || name == "." || name == ".." {
            name = "shared_file"
        }
        return name.replacingOccurrences(of: "/", with: "_")
    }

    /// The pill's Finder button: reveal the finished file or batch folder.
    @MainActor
    func revealTransferInFinder() {
        let target = transfer?.savedURL ?? lastRevealURL ?? Self.downloadsDirectory
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    /// `~/Downloads/<name>`, suffixed when that name is taken.
    static func uniqueDownloadURL(_ rawName: String) -> URL {
        uniqueURL(in: downloadsDirectory, name: rawName)
    }

    private static func uniqueURL(in directory: URL, name: String) -> URL {
        let safeName = safeFileName(name)
        var candidate = directory.appendingPathComponent(safeName)
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            candidate = directory.appendingPathComponent(next)
            index += 1
        }
        return candidate
    }

    static func makeDownloadFolder(_ name: String) throws -> URL {
        let directory = downloadsDirectory
        let base = safeFileName(name)
        var folder = directory.appendingPathComponent(base)
        var index = 2
        while FileManager.default.fileExists(atPath: folder.path) {
            folder = directory.appendingPathComponent("\(base) (\(index))")
            index += 1
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A file inside a fresh batch folder; keeps duplicate names from overwriting.
    static func uniqueFileURL(in folder: URL, name: String) -> URL {
        uniqueURL(in: folder, name: name)
    }

    static var downloadsDirectory: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }
}
