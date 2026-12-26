import AppKit
import CryptoKit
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
    private func syncDeferredShareManifestIfNeeded() {
        guard deferredShareManifest else { return }
        deferredShareManifest = false
        guard transfer == nil, phoneShareCount > 0 else { return }
        Task { @MainActor [weak self] in await self?.syncPendingShares() }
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
            phase: phase
        )
    }

    /// Streams every item to `~/Downloads`; a multi-item batch lands in one
    /// human-readable folder instead of loose, hard-to-sort files.
    @MainActor
    private func startReceive(_ items: [PhoneShare], batch: String?) {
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
                    let created = try Self.makeDownloadFolder(batch)
                    folder = created
                    self.pendingReceiveFolder = created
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
        guard isGattConnected else {
            let name = reusingBatch.map(Self.pillTitle(forBatch:)) ?? Self.pillName(for: files)
            transfer = TransferState(
                direction: .outgoing,
                displayName: name,
                isFolder: Self.isFolderSend(files),
                itemCount: files.count,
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
        transfer = TransferState(
            direction: .outgoing,
            displayName: batch.map(Self.pillTitle(forBatch:)) ?? Self.pillName(for: urls),
            isFolder: Self.isFolderSend(urls),
            itemCount: urls.count,
            phase: .progress
        )
        pendingSendRoot = nil
        startRun(
            direction: .outgoing,
            cancelledLog: "share send cancelled",
            failedLog: "share failed"
        ) { run in
            let total = await Self.totalByteCount(urls)
            try self.checkActive(run)
            self.transfer?.totalBytes = total
            let fs = try await self.shareClient()
            for level in Self.pathLevels(destFolder) {
                try await fs.ensureCollection(level)
            }
            try self.checkActive(run)
            let root: String
            if let batch {
                root = "\(destFolder)/\(Self.safeFileName(batch))"
                try await fs.ensureCollection(root)
                try self.checkActive(run)
                self.pendingSendRoot = root
            } else {
                root = destFolder
            }
            var done: Int64 = 0
            for url in urls {
                try self.checkActive(run)
                done += try await self.upload(url, into: root, fs: fs, base: done, run: run)
                try self.checkActive(run)
                self.publishTransferProgress(done, run: run)
            }
            try self.checkActive(run)
            self.clearSendSlot()
            // A sent file still exists here: reveal the source in Finder.
            self.completeTransfer(.succeeded, reveal: urls.first)
            // An `.apk` is meant to be installed on the phone, not hunted
            // for in Files later, so the pill offers the install directly.
            if self.isInstallSharedApksEnabled, urls.count == 1,
               urls[0].pathExtension.lowercased() == "apk" {
                self.transfer?.installURL = urls[0]
                // The send already landed it at root/<name>: Install can
                // point CB04 0x0B straight at it, no second upload.
                self.transfer?.installRemotePath =
                    "\(root.hasPrefix("/") ? String(root.dropFirst()) : root)/\(Self.safeShareName(urls[0]))"
            }
            let seconds = max(0.001, Date().timeIntervalSince(self.shareStartedAt))
            self.appendLog(String(
                format: "%@ → Android · %.1f MB in %.1fs (%.1f MB/s)",
                self.transfer?.displayName ?? "share",
                Double(done) / 1_000_000,
                seconds,
                Double(done) / seconds / 1_000_000
            ))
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

    /// Intent-aware receive: a single image or PDF opens in Quick Look, so the file
    /// is usable at once. Everything still lands in Downloads, so nothing is hidden or moved.
    @MainActor
    private func applyReceiveIntent(_ files: [URL], folder: URL?) {
        guard folder == nil, files.count == 1, let file = files.first else { return }
        let type = try? file.resourceValues(forKeys: [.contentTypeKey]).contentType
        if isPreviewReceivedFilesEnabled,
           type?.conforms(to: .pdf) == true || type?.conforms(to: .image) == true {
            QuickLookPreview.present(file)
            appendLog("previewing \(file.lastPathComponent)")
        }
    }

    // MARK: - Install

    /// The pill's Install action. A just-sent APK is already on the phone,
    /// so install it in place (CB04 0x0B only); anything else takes the
    /// Finder double-click path below, which uploads first.
    /// Mirrors the Android CB04 0x0B path check (`Download/…apk`,
    /// `[A-Za-z0-9._/-]+`): filenames with spaces etc. cannot be
    /// installed in place and keep the re-upload path.
    static func isInstallableRemotePath(_ path: String) -> Bool {
        !path.contains("..")
            && path.range(of: #"^Download/[A-Za-z0-9._/-]+\.apk$"#, options: .regularExpression) != nil
    }

    @MainActor
    func installSharedAPK() {
        guard let url = transfer?.installURL else { return }
        if let remotePath = transfer?.installRemotePath,
           Self.isInstallableRemotePath(remotePath) {
            installSentAPK(remotePath: remotePath, localURL: url)
        } else {
            transfer?.installURL = nil
            installAPK(url)
        }
    }

    /// Installs an APK the send already landed on the phone: no second
    /// upload, the pill goes straight to Installing….
    @MainActor
    private func installSentAPK(remotePath: String, localURL: URL) {
        guard transfer?.isActive != true else {
            appendLog("install blocked · transfer in progress")
            return
        }
        let name = localURL.lastPathComponent
        // Mutate the arrived state in place (same transfer ID): the Live
        // Activity updates to Installing… in place instead of ending and
        // re-requesting, which left a gap (or a pill) on macOS 27.3.
        // installURL/installRemotePath stay on the state for Retry.
        transfer?.phase = .installing
        appendLog("installing \(name) on the Android…")
        startRun(
            direction: .outgoing,
            cancelledLog: "install cancelled",
            failedLog: "APK install failed",
            failureText: { "Install failed · \($0)" }
        ) { run in
            _ = try await self.ble.installApkAtPath(remotePath)
            try self.checkActive(run)
            self.appendLog("installed \(name) on the Android")
            self.transfer?.installURL = nil
            self.transfer?.installRemotePath = nil
            self.completeTransfer(.succeeded, reveal: localURL)
        }
    }

    /// Installs an APK file (Finder double-click / Open With AdbBle, or the
    /// share pill above) over the transfer layer: pill shows Sending % for
    /// the PUT, then Installing… for the phone-side `pm install`, then the
    /// usual succeeded/failed capsule. The phone app is replaced in place.
    /// Same-or-newer already on the phone (ADB `dumpsys` versionCode check)
    /// skips Sending/Installing and flashes the succeeded card instead.
    /// On success the app also opens in single-app mirror.
    @MainActor
    func installAPK(_ url: URL) {
        guard transfer?.isActive != true else {
            appendLog("install blocked · transfer in progress")
            return
        }
        let name = url.lastPathComponent
        let metadata = try? ApkMetadata.read(url: url)
        // A Play base APK whose config splits are not in this file can never
        // install (INSTALL_FAILED_MISSING_SPLIT): fail in the pill at once
        // instead of after a full on-demand ADB round-trip.
        if let metadata,
           let required = metadata.requiredSplitTypes, !required.isEmpty,
           required.contains("__abi"), metadata.architectures.isEmpty {
            transfer = TransferState(
                direction: .outgoing,
                displayName: name,
                isFolder: false,
                itemCount: 1,
                phase: .failed("Split APK · base file only, splits missing"),
                installURL: url
            )
            appendLog("install blocked · \(name) requires splits (\(required)) but ships no native libs; install the full bundle")
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.transfer?.isActive != true else {
                self?.appendLog("install blocked · transfer in progress")
                return
            }
            // Already on the phone at the same build or newer: no upload, no
            // Sending/Installing — flash the succeeded card, open mirror.
            // Same versionCode must also match the installed APK hash, so a
            // rebuilt APK with the same version still installs. ADB down or
            // unknown version/hash falls through to the full install.
            if let metadata, let serial = self.endpoint?.address, self.isAdbConnected,
               let pkg = Self.mirrorablePackage(metadata),
               let want = metadata.versionCode,
               let have = await self.adb.installedVersionCode(pkg, serial: serial),
               have >= want {
                var skipInstall = have > want
                if have == want, let local = await Self.fileSHA256(url),
                   let installed = await self.adb.installedAPKSHA256(pkg, serial: serial) {
                    skipInstall = local.caseInsensitiveCompare(installed) == .orderedSame
                }
                if skipInstall {
                    self.transfer = TransferState(
                        direction: .outgoing,
                        displayName: name,
                        isFolder: false,
                        itemCount: 1,
                        phase: .progress
                    )
                    self.completeTransfer(.succeeded)
                    self.appendLog("\(name) · phone has \(pkg) v\(have) ≥ APK v\(want), skipping install")
                    self.mirrorWindowRequest?(MirrorWindowRequest(open: true, targetPackage: pkg))
                    return
                }
            }
            self.beginAPKInstall(url, metadata: metadata)
        }
    }

    /// SHA-256 of a local file, read off the main thread.
    private static func fileSHA256(_ url: URL) async -> String? {
        await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }.value
    }

    /// Package worth mirroring after install: valid shape, non-empty.
    private static func mirrorablePackage(_ metadata: ApkMetadata) -> String? {
        let pkg = metadata.packageName
        return MirrorTarget.isValidPackageName(pkg) ? pkg : nil
    }

    @MainActor
    private func beginAPKInstall(_ url: URL, metadata: ApkMetadata?) {
        let name = url.lastPathComponent
        // Transfer-layer install: PUT the APK to /Download over the share
        // engine (pill shows Sending %), then CB04 0x0B makes the Android
        // `pm install` it via Shizuku (pill shows Installing…). No adb
        // transport at any point, so a dozing phone still installs.
        transfer = TransferState(
            direction: .outgoing,
            displayName: name,
            isFolder: false,
            itemCount: 1,
            phase: .progress,
            // Kept only so a failed pill's Retry can re-run this install;
            // cleared on success, before the chip renders.
            installURL: url
        )
        appendLog("installing \(name) on the Android…")
        startRun(
            direction: .outgoing,
            cancelledLog: "install cancelled",
            failedLog: "APK install failed",
            failureText: { "Install failed · \($0)" }
        ) { run in
            let total = await Self.totalByteCount([url])
            try self.checkActive(run)
            self.transfer?.totalBytes = total
            let fs = try await self.shareClient()
            for level in Self.pathLevels("/Download") {
                try await fs.ensureCollection(level)
                try self.checkActive(run)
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
            try self.checkActive(run)
            self.transfer?.phase = .installing
            _ = try await self.ble.installApkAtPath("Download/\(tempName)")
            try self.checkActive(run)
            self.appendLog("installed \(name) on the Android")
            self.transfer?.installURL = nil
            self.completeTransfer(.succeeded, reveal: url)
            if let metadata, let pkg = Self.mirrorablePackage(metadata) {
                self.mirrorWindowRequest?(MirrorWindowRequest(open: true, targetPackage: pkg))
            }
        }
    }

    // MARK: - Run harness

    /// MainActor state check for a transfer body: throws once this run is no
    /// longer the current one (cancel, supersede) or the task was cancelled.
    @MainActor
    private func checkActive(_ run: UUID) throws {
        try Task.checkCancellation()
        if shareRun != run { throw CancellationError() }
    }

    /// One task per transfer. The run token guards every state write and the
    /// single catch decides cancel vs failure, so no body repeats that exit.
    @MainActor
    private func startRun(
        direction: TransferState.Direction,
        cancelledLog: String,
        failedLog: String,
        slotEmptiedLog: String? = nil,
        failureText: (@Sendable (String) -> String)? = nil,
        _ body: @escaping @MainActor @Sendable (UUID) async throws -> Void
    ) {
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
                try await body(run)
            } catch {
                guard self.shareRun == run else { return }
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    self.finishCancelledTransfer(direction)
                    self.appendLog(cancelledLog)
                } else if let slotEmptiedLog, self.shareSlotEmptied {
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
        guard let current = transfer else { return }
        shareRun = nil
        shareTask?.cancel()
        shareTask = nil
        finishCancelledTransfer(current.direction)
    }

    /// Shared exit for a cancel: clear the pill, partial files and phone items.
    /// An outgoing batch folder that only half filled is deleted on the phone.
    @MainActor
    private func finishCancelledTransfer(_ direction: TransferState.Direction) {
        transferProgressGate.reset()
        transfer = nil
        if direction == .incoming {
            discardReceivedFiles()
            let items = pendingReceive
            clearReceiveSlot()
            removeSharesOnPhone(items)
        } else {
            let root = pendingSendRoot
            clearSendSlot()
            if let root, let fs = shareFs {
                Task { try? await fs.delete(root) }
            }
        }
        syncDeferredShareManifestIfNeeded()
    }

    /// Retry the last failed push or pull without asking the user for anything.
    @MainActor
    func retryTransfer() {
        guard let current = transfer, current.phase != .progress else { return }
        switch current.direction {
        case .outgoing:
            let urls = pendingSendURLs
            guard !urls.isEmpty else {
                // A failed install keeps its URL on the pill: Retry
                // re-installs in place when the sent file is usable,
                // else falls back to the re-upload install.
                if let url = current.installURL,
                   let remotePath = current.installRemotePath,
                   Self.isInstallableRemotePath(remotePath) {
                    installSentAPK(remotePath: remotePath, localURL: url)
                } else {
                    transfer = nil
                    if let url = current.installURL {
                        installAPK(url)
                    }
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
        case .installing, .succeeded:
            // The install session keeps running detached; its completion
            // no-ops once the pill is gone.
            transfer = nil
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
        // Install offer lingers a minute (Live Activity same schedule);
        // plain results clear fast.
        scheduleTerminalTransferClear(id: state.id, after: state.installURL != nil ? 60 : 4)
    }

    @MainActor
    private func failTransfer(_ message: String) {
        let short = message.contains("GATT service") || message.contains("not connected")
            ? "Android not connected"
            : message
        guard transfer != nil else { return }
        transfer?.phase = .failed(short)
        // Same resting schedule as the Live Activity's failed card, so a
        // failed transfer never stays stuck after the card closes.
        if let id = transfer?.id { scheduleTerminalTransferClear(id: id, after: 60) }
    }

    /// Clears a terminal (succeeded/failed) transfer after `seconds`,
    /// unless a newer transfer or phase replaced it meanwhile.
    @MainActor
    private func scheduleTerminalTransferClear(id: UUID, after seconds: TimeInterval) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.transfer?.id == id,
                  let phase = self.transfer?.phase else { return }
            let isTerminal: Bool = switch phase {
            case .succeeded, .failed: true
            default: false
            }
            guard isTerminal else { return }
            self.transfer = nil
            self.syncDeferredShareManifestIfNeeded()
        }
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

    /// Fetches the phone FsServer endpoint, retrying once after 400 ms if port == 0
    /// (covers back-to-back teardown/wake races without falsely reporting missing permission).
    @MainActor
    private func resolvedFsEndpoint() async throws -> (ip: String, port: Int, token: String) {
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
    private func shareClient() async throws -> PhoneFs {
        let endpoint = try await resolvedFsEndpoint()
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
            let endpoint = try await resolvedFsEndpoint()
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

    private func clearSendSlot() {
        pendingSendURLs = []
        pendingSendRoot = nil
        pendingSendBatch = nil
        pendingSendDest = nil
    }

    private func clearReceiveSlot() {
        pendingReceive = []
        pendingReceiveBatch = nil
        pendingReceiveFolder = nil
        pendingReceiveURLs = []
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

    /// A path in `directory` that no file or folder holds yet, ` (2)`, ` (3)`… on a clash.
    static func uniqueURL(in directory: URL, name: String) -> URL {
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
        let folder = uniqueURL(in: downloadsDirectory, name: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static var downloadsDirectory: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }
}
