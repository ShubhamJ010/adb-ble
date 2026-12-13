import Foundation

extension AppModel {
    /// Mounts the phone's `/sdcard` as a Finder volume (ADR-007).
    ///
    /// Phone side: ephemeral HTTP file server started by CB04. Mac side: this
    /// loopback WebDAV bridge plus a NetFS mount. Nothing is left running on
    /// either device while the mount is closed.
    func toggleStorageMount() {
        // A mount already in flight: a second toggle would start a second
        // listener and a second mount, and only one of them would be tracked.
        guard !isStorageBusy else { return }
        if isStorageServing {
            unmountStorage()
        } else {
            mountStorage()
        }
    }

    func mountStorage(headless: Bool = false) {
        guard !isStorageBusy, !isStorageServing else { return }
        guard isGattConnected else {
            errorText = "Connect to the phone before mounting storage"
            appendLog("storage mount blocked · phone not connected")
            return
        }
        isStorageBusy = true
        storageEpoch += 1
        let epoch = storageEpoch
        storageError = nil
        Task { @MainActor in
            do {
                let endpoint = try await ble.fsEndpoint()
                guard endpoint.port > 0 else { throw FsError.needsPermission }
                guard epoch == storageEpoch else { return }

                let fs = PhoneFs(ip: endpoint.ip, port: endpoint.port, token: endpoint.token)
                fs.onWake = { [weak self] in await self?.wakeStorageServer() ?? false }
                let shareName = StorageMount.sanitizedShareName(deviceName)
                let server = WebDavServer(fs: fs, shareName: shareName)
                // WebDavServer fires these on its own queue; AppModel state is
                // main-thread only, so hop before touching it.
                server.onActivity = { [weak self] in
                    DispatchQueue.main.async { self?.storageLastActivity = Date() }
                }
                server.onLog = { [weak self] line in
                    DispatchQueue.main.async { self?.appendLog(line) }
                }
                server.onTransferSpeed = { [weak self] bytesPerSecond, download in
                    // Runs on the WebDAV queue; AppModel state is main-thread only.
                    Task { @MainActor in
                        self?.recordStoragePeak(bytesPerSecond, download: download)
                    }
                }
                server.onSyncActivity = { [weak self] folder, download, bytes, rate in
                    Task { @MainActor in
                        self?.recordStorageSync(folder: folder, download: download, bytes: bytes, rate: rate)
                    }
                }
                try server.start()
                guard epoch == storageEpoch else {
                    server.stop()
                    return
                }

                storageServer = server
                phoneFs = fs
                // A mount that never appears, or one a superseded attempt left
                // behind, must not keep a loopback listener or a mount alive.
                defer {
                    if !isStorageServing || epoch != storageEpoch {
                        storageHostAlias?.stop()
                        storageHostAlias = nil
                        server.stop()
                        storageServer = nil
                        phoneFs = nil
                    }
                }

                // Headless: loopback server only, no Finder mount. rclone (or
                // curl) talks HTTP straight to it, skipping webdavfs_agent.
                if headless {
                    resetStorageSync()
                    isStorageHeadless = true
                    isStorageBusy = false
                    storageLastActivity = Date()
                    appendLog("storage headless · \(server.loopbackURL ?? "")")
                    startStorageIdleWatch()
                    return
                }

                // DNS-SD registration and `NetFSMountURLSync` block for seconds
                // against a slow phone, so the whole handshake runs off main.
                let port = server.port
                let setup = try await Task.detached(priority: .userInitiated) {
                    () throws -> (alias: LocalBonjourHost?, path: String, fallback: String?) in
                    let alias = LocalBonjourHost(shareName: shareName, port: port)
                    var fallback: String?
                    let path: String
                    if let fqdn = alias?.fqdn {
                        do {
                            path = try StorageMount.mount(port: port, shareName: shareName, host: fqdn)
                        } catch {
                            fallback = error.localizedDescription
                            path = try StorageMount.mount(port: port, shareName: shareName)
                        }
                    } else {
                        path = try StorageMount.mount(port: port, shareName: shareName)
                    }
                    return (alias, path, fallback)
                }.value

                if let fallback = setup.fallback {
                    appendLog("storage .local mount fallback (\(fallback))")
                }
                guard epoch == storageEpoch else {
                    setup.alias?.stop()
                    StorageMount.unmount(path: setup.path)
                    return
                }

                storageHostAlias = setup.alias
                storageMountPath = setup.path
                // `NSWorkspace` is AppKit; keep it on the main thread now that
                // the blocking mount handshake is finished.
                StorageMount.applyPhoneIcon(to: setup.path)
                storageLastActivity = Date()
                isStorageMounted = true
                isStorageBusy = false
                appendLog("storage mounted · \(setup.path)")
                startStorageIdleWatch()
                await refreshStorageInfo()
            } catch {
                guard epoch == storageEpoch else { return }
                isStorageMounted = false
                isStorageBusy = false
                storageError = error.localizedDescription
                errorText = error.localizedDescription
                if headless {
                    ClipboardNotifier.shared.notifyText(
                        title: "Sync failed to start", body: error.localizedDescription)
                }
                appendLog("storage mount failed · \(error.localizedDescription)")
            }
        }
    }

    /// Clean unmount + CB04 stop. Used by the toggle, quit, sleep and the hard TTL.
    /// Runs `umount` off the main thread by default so the UI never freezes; pass
    /// `synchronous: true` only on app termination.
    func unmountStorage(notifyPhone: Bool = true, synchronous: Bool = false) {
        // Invalidates any mount still in flight so it stops its own listener.
        storageEpoch += 1
        storageIdleTimer?.invalidate()
        storageIdleTimer = nil
        let path = storageMountPath
        let alias = storageHostAlias
        let server = storageServer
        storageMountPath = nil
        storageHostAlias = nil
        storageServer = nil
        phoneFs = nil

        if let path, !synchronous {
            isStorageBusy = true
            Task.detached(priority: .userInitiated) {
                StorageMount.unmount(path: path)
                await MainActor.run { [weak self] in
                    self?.finishUnmountCleanup(alias: alias, server: server, notifyPhone: notifyPhone)
                }
            }
            return
        }

        if let path {
            StorageMount.unmount(path: path)
        }
        finishUnmountCleanup(alias: alias, server: server, notifyPhone: notifyPhone)
    }

    private func finishUnmountCleanup(alias: LocalBonjourHost?, server: WebDavServer?, notifyPhone: Bool) {
        alias?.stop()
        server?.stop()
        storageInfo = nil
        storageRootItems = nil
        storageInfoAt = nil
        storagePeakKey = nil
        storagePeakDown = nil
        storagePeakUp = nil
        resetStorageSync()
        isStorageMounted = false
        isStorageHeadless = false
        isStorageBusy = false
        if notifyPhone, isGattConnected {
            ble.stopFsServer()
        }
        appendLog("storage unmounted")
    }

    /// Capacity, hardware and Wi-Fi rate for the Device card. Two cheap calls,
    /// only while the mount is up; the refresh button is the only trigger, so
    /// the phone's file server still idles out and nothing is polled.
    @MainActor
    func refreshStorageInfo() async {
        guard isStorageMounted, let fs = phoneFs, !isStorageRefreshing else { return }
        isStorageRefreshing = true
        defer { isStorageRefreshing = false }
        do {
            let info = try await fs.deviceInfo()
            storageInfo = info
            storageInfoAt = Date()
            loadStoragePeak(info, ip: fs.ip)
            if let free = info.free, let total = info.total {
                appendLog("storage info · \(info.model ?? "phone") · free \(free / 1_000_000) MB of \(total / 1_000_000) MB")
            }
        } catch {
            appendLog("storage info failed · \(error.localizedDescription)")
        }
        storageRootItems = (try? await fs.list("/"))?.count
    }

    /// Best WebDAV speed for this Wi-Fi + phone, cached in UserDefaults so the
    /// card can show the link's ceiling before the first transfer of a session.
    /// A different LAN IP or phone model starts from nothing rather than
    /// borrowing another link's number.
    private func loadStoragePeak(_ info: PhoneFs.DeviceInfo, ip: String) {
        let key = Self.storageLinkKey(ip: ip, model: info.model)
        guard key != storagePeakKey else { return }
        storagePeakKey = key
        let defaults = UserDefaults.standard
        storagePeakDown = defaults.object(forKey: "storagePeakDown.\(key)") as? Double
        storagePeakUp = defaults.object(forKey: "storagePeakUp.\(key)") as? Double
    }

    /// Keeps the highest measured transfer speed for the current link. Peaks
    /// never go down, so hitting refresh cannot make the pill jump around.
    @MainActor
    func recordStoragePeak(_ bytesPerSecond: Double, download: Bool) {
        guard isStorageMounted, let fs = phoneFs else { return }
        let key = Self.storageLinkKey(ip: fs.ip, model: storageInfo?.model)
        if key != storagePeakKey {
            storagePeakKey = key
            let defaults = UserDefaults.standard
            storagePeakDown = defaults.object(forKey: "storagePeakDown.\(key)") as? Double
            storagePeakUp = defaults.object(forKey: "storagePeakUp.\(key)") as? Double
        }
        let defaults = UserDefaults.standard
        if download {
            guard bytesPerSecond > storagePeakDown ?? 0 else { return }
            storagePeakDown = bytesPerSecond
            defaults.set(bytesPerSecond, forKey: "storagePeakDown.\(key)")
        } else {
            guard bytesPerSecond > storagePeakUp ?? 0 else { return }
            storagePeakUp = bytesPerSecond
            defaults.set(bytesPerSecond, forKey: "storagePeakUp.\(key)")
        }
    }

    private static func storageLinkKey(ip: String, model: String?) -> String {
        "\(ip)|\(model ?? "")"
    }

    /// One completed headless transfer. The sync card shows while transfers
    /// keep landing, switches to Done after 5s quiet, removes itself 10s
    /// after that. Label keeps the session's first folder/direction; later
    /// folders/directions only widen the byte total (`storageSyncMulti`).
    @MainActor
    func recordStorageSync(folder: String, download: Bool, bytes: Int64, rate: Double?) {
        guard isStorageHeadless, bytes > 0 else { return }
        storageLastActivity = Date()
        // Transfer after Done = new session. Old total/rate must not leak in.
        if storageSyncDone { resetStorageSync() }
        let started = !storageSyncActive
        if started {
            storageSyncFolder = folder
            storageSyncDownload = download
        } else if folder != storageSyncFolder || download != storageSyncDownload {
            storageSyncMulti = true
        }
        storageSyncBytes += bytes
        if let rate { storageSyncRate = rate }
        storageSyncActive = true
        storageSyncDone = false
        if started {
            ClipboardNotifier.shared.notifyText(
                title: "Sync started",
                body: download ? "\(folder) to this Mac" : "This Mac to \(folder)")
        }
        storageSyncSettle?.cancel()
        storageSyncSettle = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, self.isStorageHeadless, self.storageSyncActive else { return }
            self.storageSyncActive = false
            self.storageSyncDone = true
            let total = Self.syncBytesText(self.storageSyncBytes)
            ClipboardNotifier.shared.notifyText(
                title: "Sync complete",
                body: self.storageSyncMulti
                    ? "\(total) copied over headless WebDAV"
                    : (download
                        ? "\(total) copied from \(folder)"
                        : "\(total) copied to \(folder)"))
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, self.isStorageHeadless, self.storageSyncDone else { return }
            self.resetStorageSync()
        }
    }

    private static func syncBytesText(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useMB, .useGB]
        return formatter.string(fromByteCount: bytes)
    }

    func resetStorageSync() {
        storageSyncSettle?.cancel()
        storageSyncSettle = nil
        storageSyncFolder = nil
        storageSyncMulti = false
        storageSyncDownload = false
        storageSyncBytes = 0
        storageSyncRate = nil
        storageSyncActive = false
        storageSyncDone = false
    }

    /// Branded name for the card: Finder names the volume after the host, so the
    /// phone's own model is what the UI shows instead.
    var storageDisplayName: String {
        "Phone Storage"
    }

    /// Phone-side idle sleep: the listener closes, the mount stays. The next
    /// request wakes it over CB04 and retargets the proxy at the new port.
    /// Called from the WebDAV queue, so it hops to the main thread before
    /// touching AppModel state.
    @MainActor
    func wakeStorageServer() async -> Bool {
        guard isGattConnected else { return false }
        do {
            let endpoint = try await ble.fsEndpoint()
            guard endpoint.port > 0 else { return false }
            phoneFs?.retarget(ip: endpoint.ip, port: endpoint.port, token: endpoint.token)
            appendLog("storage server woken · \(endpoint.ip):\(endpoint.port)")
            return true
        } catch {
            appendLog("storage wake failed · \(error.localizedDescription)")
            return false
        }
    }

    /// Stage 2 hard TTL: after 30 idle minutes drop the mount and the phone port.
    private func startStorageIdleWatch() {
        storageIdleTimer?.invalidate()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isStorageServing else { return }
                if Date().timeIntervalSince(self.storageLastActivity) > 30 * 60 {
                    self.appendLog("storage idle 30 min · unmounting")
                    self.unmountStorage()
                }
            }
        }
        timer.tolerance = 15
        RunLoop.main.add(timer, forMode: .common)
        storageIdleTimer = timer
    }
}
