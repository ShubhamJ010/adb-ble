import Foundation
import CryptoKit

extension AppModel {
    @MainActor
    func startSend(_ urls: [URL], batch existingBatch: String? = nil, destFolder: String = "/Download") {
        let batch = urls.count > 1 ? (existingBatch ?? Self.batchFolderName()) : nil
        transferStore.pendingSendBatch = batch
        transferStore.transfer = TransferState(
            direction: .outgoing,
            displayName: batch.map(Self.pillTitle(forBatch:)) ?? Self.pillName(for: urls),
            isFolder: Self.isFolderSend(urls),
            itemCount: urls.count,
            phase: .progress
        )
        transferStore.pendingSendRoot = nil
        startRun(
            direction: .outgoing,
            cancelledLog: "share send cancelled",
            failedLog: "share failed"
        ) { run in
            let total = await Self.totalByteCount(urls)
            try self.checkActive(run)
            self.transferStore.transfer?.totalBytes = total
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
                self.transferStore.pendingSendRoot = root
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
                self.transferStore.transfer?.installURL = urls[0]
                // The send already landed it at root/<name>: Install can
                // point CB04 0x0B straight at it, no second upload.
                self.transferStore.transfer?.installRemotePath =
                    "\(root.hasPrefix("/") ? String(root.dropFirst()) : root)/\(Self.safeShareName(urls[0]))"
            }
            let seconds = max(0.001, Date().timeIntervalSince(self.transferStore.shareStartedAt))
            self.appendLog(String(
                format: "%@ → Android · %.1f MB in %.1fs (%.1f MB/s)",
                self.transferStore.transfer?.displayName ?? "share",
                Double(done) / 1_000_000,
                seconds,
                Double(done) / seconds / 1_000_000
            ))
        }
    }

    /// Files go up as one `PUT /fs/raw`; folders mirror their tree with `mkdir`
    /// plus the same PUT, which is all `FsServer` needs (ADR-008).
    func upload(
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
    func applyReceiveIntent(_ files: [URL], folder: URL?) {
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
        guard let url = transferStore.transfer?.installURL else { return }
        if let remotePath = transferStore.transfer?.installRemotePath,
           Self.isInstallableRemotePath(remotePath) {
            installSentAPK(remotePath: remotePath, localURL: url)
        } else {
            transferStore.transfer?.installURL = nil
            installAPK(url)
        }
    }

    /// Installs an APK the send already landed on the phone: no second
    /// upload, the pill goes straight to Installing….
    @MainActor
    func installSentAPK(remotePath: String, localURL: URL) {
        guard transferStore.transfer?.isActive != true else {
            appendLog("install blocked · transfer in progress")
            return
        }
        let name = localURL.lastPathComponent
        // Mutate the arrived state in place (same transfer ID): the Live
        // Activity updates to Installing… in place instead of ending and
        // re-requesting, which left a gap (or a pill) on macOS 27.3.
        // installURL/installRemotePath stay on the state for Retry.
        transferStore.transfer?.phase = .installing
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
            self.transferStore.transfer?.installURL = nil
            self.transferStore.transfer?.installRemotePath = nil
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
        guard transferStore.transfer?.isActive != true else {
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
            transferStore.transfer = TransferState(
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
            guard let self, self.transferStore.transfer?.isActive != true else {
                self?.appendLog("install blocked · transfer in progress")
                return
            }
            // Already on the phone at the same build or newer: no upload, no
            // Sending/Installing — flash the succeeded card, open mirror.
            // Same versionCode must also match the installed APK hash, so a
            // rebuilt APK with the same version still installs. ADB down or
            // unknown version/hash falls through to the full install.
            if let metadata, let serial = self.endpoint?.address, self.device.isAdbConnected,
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
                    self.transferStore.transfer = TransferState(
                        direction: .outgoing,
                        displayName: name,
                        isFolder: false,
                        itemCount: 1,
                        phase: .progress
                    )
                    self.completeTransfer(.succeeded)
                    self.appendLog("\(name) · phone has \(pkg) v\(have) ≥ APK v\(want), skipping install")
                    self.device.mirrorWindowRequest?(MirrorWindowRequest(open: true, targetPackage: pkg))
                    return
                }
            }
            self.beginAPKInstall(url, metadata: metadata)
        }
    }

    /// SHA-256 of a local file, read off the main thread.
    static func fileSHA256(_ url: URL) async -> String? {
        await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }.value
    }

    /// Package worth mirroring after install: valid shape, non-empty.
    static func mirrorablePackage(_ metadata: ApkMetadata) -> String? {
        let pkg = metadata.packageName
        return MirrorTarget.isValidPackageName(pkg) ? pkg : nil
    }

    @MainActor
    func beginAPKInstall(_ url: URL, metadata: ApkMetadata?) {
        let name = url.lastPathComponent
        // Transfer-layer install: PUT the APK to /Download over the share
        // engine (pill shows Sending %), then CB04 0x0B makes the Android
        // `pm install` it via Shizuku (pill shows Installing…). No adb
        // transport at any point, so a dozing phone still installs.
        transferStore.transfer = TransferState(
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
            self.transferStore.transfer?.totalBytes = total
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
            self.transferStore.transfer?.phase = .installing
            _ = try await self.ble.installApkAtPath("Download/\(tempName)")
            try self.checkActive(run)
            self.appendLog("installed \(name) on the Android")
            self.transferStore.transfer?.installURL = nil
            self.completeTransfer(.succeeded, reveal: url)
            if let metadata, let pkg = Self.mirrorablePackage(metadata) {
                self.device.mirrorWindowRequest?(MirrorWindowRequest(open: true, targetPackage: pkg))
            }
        }
    }

    // MARK: - Run harness

    /// MainActor state check for a transfer body: throws once this run is no
    /// longer the current one (cancel, supersede) or the task was cancelled.
    @MainActor
    func checkActive(_ run: UUID) throws {
        try Task.checkCancellation()
        if transferStore.shareRun != run { throw CancellationError() }
    }
}
