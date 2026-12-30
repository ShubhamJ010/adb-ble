import AppKit
import CoreBluetooth
import Foundation

extension BleLink {
    func writeFsStart(completion: @escaping (Result<(ip: String, port: Int, token: String), Error>) -> Void) {
        linkOp(\.charControl, park: \.pendingFs, .write(Data([BleProtocol.fsOpStart])), deadline: 12,
               timeout: "opening Android storage", completion: completion)
    }

    /// Asks the Android to install an APK it already holds at a
    /// `/sdcard`-relative path (transfer-layer install, CB04 0x0B). The
    /// Android installs via Shizuku `pm install` and replies on CB04.
    func installApkAtPath(_ path: String) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            writeInstallApk(path: path) { continuation.resume(with: $0) }
        }
    }

    func writeInstallApk(
        path: String,
        completion: @escaping (Result<Bool, Error>) -> Void
    ) {
        linkOp(\.charControl, park: \.pendingInstall,
               .write(Data([BleProtocol.installOpApk]) + Data(path.utf8)), deadline: 180,
               timeout: "installing on Android", completion: completion)
    }

    /// Asks the Android how many shared files wait for this Mac (ADR-008).
    func requestShareManifest() {
        writeIfLive(\.charControl, Data([BleProtocol.shareOpManifest]))
    }

    /// Android closes its file server. Safe to send when nothing is mounted.
    func stopFsServer() {
        writeIfLive(\.charControl, Data([BleProtocol.fsOpStop]))
    }

    /// Tells the Android whether to auto-sync new OEM screenshots via MediaStore observer.
    func writeScreenshotSyncEnabled(_ enabled: Bool) {
        writeImageFeatureFlag(opcode: 0x04, enabled: enabled)
    }

    /// Tells the Android whether to sync images copied to the clipboard.
    func writeClipboardImageSyncEnabled(_ enabled: Bool) {
        writeImageFeatureFlag(opcode: 0x05, enabled: enabled)
    }

    func writeImageFeatureFlag(opcode: UInt8, enabled: Bool) {
        writeIfLive(\.charImage, Data([opcode, enabled ? 0x01 : 0x00]))
    }

    // MARK: - Live Clipboard Sync (Android <-> Mac)

    func startLiveSync() {
        guard !isLiveSyncing else { return }
        isLiveSyncing = true
        syncPasteboardWatcher()

        if let link = live(\.charLatest) {
            link.peripheral.setNotifyValue(true, for: link.char)
        }
    }

    func stopLiveSync() {
        isLiveSyncing = false
        syncPasteboardWatcher()
        if let link = live(\.charLatest) {
            // Clip notifications may still want `CB01`.
            link.peripheral.setNotifyValue(isClipboardNotifySubscribed, for: link.char)
        }
    }

    func setPasteboardNotificationEnabled(_ enabled: Bool) {
        isPasteboardNotificationEnabled = enabled
        syncPasteboardWatcher()
    }

    /// Subscribes to `CB01` without starting the two-way clipboard bridge.
    func setClipNotifications(_ enabled: Bool) {
        isClipboardNotifySubscribed = enabled
        guard let link = live(\.charLatest) else { return }
        link.peripheral.setNotifyValue(enabled || isLiveSyncing, for: link.char)
    }

    // MARK: - CB06 Notification Forwarding

    /// Tracks notification-forwarding preference (`wantsLiveLink`) and refreshes
    /// CB06 config on enable. CB06 stays subscribed while connected because 0x0E
    /// (media controls) and 0x0F (stream opened/dismissed) share it.
    func setNotifForwarding(_ enabled: Bool) {
        isNotifForwardSubscribed = enabled
        guard enabled, let link = live(\.charNotif) else { return }
        link.peripheral.readValue(for: link.char)
    }

    func readNotifConfig() {
        guard let link = live(\.charNotif) else { return }
        link.peripheral.readValue(for: link.char)
    }

    func writeNotifCommand(opcode: UInt8, body: [String: Any]? = nil) {
        writeIfLive(\.charNotif, CborCodec.encodeCommand(opcode: opcode, body: body))
    }

    /// Fetches `/app/...` or `/clip/image` over BLE L2CAP CoC when Wi-Fi HTTP is unavailable.
    @MainActor
    func fetchViaL2cap(psm: UInt16, path: String, maxBytes: Int = 2 * 1024 * 1024) async -> Data? {
        guard let channel = await openL2capChannel(psm: psm) else {
            dropL2capPsm()
            return nil
        }
        // Bail before starting the exchange — and close the channel the
        // cancelled open just produced, or it leaks.
        guard !Task.isCancelled else {
            Self.closeL2capChannel(channel)
            return nil
        }
        guard let res = await L2capSession.exchange(
            channel: channel,
            method: "GET",
            path: path,
            token: PhoneHttp.authToken,
            maxResponseBytes: maxBytes
        ), res.status == 200, !res.body.isEmpty else {
            return nil
        }
        return res.body
    }

    @MainActor
    func ensureL2capPsm() async -> UInt16? {
        if phoneL2capPsm > 0 { return UInt16(phoneL2capPsm) }
        let portInfo = await withCheckedContinuation { (cont: CheckedContinuation<(port: Int, psm: Int)?, Never>) in
            requestImagePushPort { result in
                cont.resume(returning: try? result.get())
            }
        }
        guard let psm = portInfo?.psm, psm > 0 else { return nil }
        phoneL2capPsm = psm
        return UInt16(psm)
    }

    /// Uploads `/clip/image` over BLE L2CAP CoC when Wi-Fi HTTP is unavailable.
    @MainActor
    func uploadViaL2cap(psm: UInt16, path: String, mimeType: String, body: Data) async -> Data? {
        guard let channel = await openL2capChannel(psm: psm) else {
            dropL2capPsm()
            return nil
        }
        guard !Task.isCancelled else {
            Self.closeL2capChannel(channel)
            return nil
        }
        guard let res = await L2capSession.exchange(
            channel: channel,
            method: "POST",
            path: path,
            token: PhoneHttp.authToken,
            mime: mimeType,
            body: body,
            maxResponseBytes: 4096
        ), res.status == 200 else {
            return nil
        }
        return res.body
    }

    /// `CBL2CAPChannel` has no close; closing its streams ends the channel
    /// (same teardown `L2capSession.runLoopMain` uses).
    static func closeL2capChannel(_ channel: CBL2CAPChannel) {
        channel.inputStream.close()
        channel.outputStream.close()
    }

    /// Cached PSM is only valid for the current listen socket; drop it on failure.
    func dropL2capPsm() {
        phoneL2capPsm = 0
    }

    func failPendingL2capOpens() {
        let opens = pendingL2capOpens
        pendingL2capOpens.removeAll()
        opens.forEach { $0.continuation.resume(returning: nil) }
    }

    @MainActor
    func openL2capChannel(psm: UInt16) async -> CBL2CAPChannel? {
        guard psm > 0, let p = activePeripheral, p.state == .connected else { return nil }
        let requested = CBL2CAPPSM(psm)
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                self.pendingL2capOpens.append(PendingL2capOpen(id: id, psm: requested, continuation: cont))
                if Task.isCancelled {
                    if let idx = self.pendingL2capOpens.firstIndex(where: { $0.id == id }) {
                        self.pendingL2capOpens.remove(at: idx).continuation.resume(returning: nil)
                    }
                    return
                }
                p.openL2CAPChannel(requested)
            }
        } onCancel: {
            // Hop to the main actor: the pending list is main-actor state.
            // Whoever removes the entry resumes it, so didOpen and this race
            // exactly once; a channel arriving after removal is closed by
            // `peripheral(_:didOpen:)`'s no-waiter path.
            Task { @MainActor [weak self] in
                guard let self,
                      let idx = self.pendingL2capOpens.firstIndex(where: { $0.id == id }) else { return }
                self.pendingL2capOpens.remove(at: idx).continuation.resume(returning: nil)
            }
        }
    }

    var wantsPasteboardWatcher: Bool {
        isLiveSyncing || isPasteboardNotificationEnabled || isMirrorClipboardPaused
    }

    func syncPasteboardWatcher() {
        if wantsPasteboardWatcher {
            guard liveSyncTimer == nil else { return }
            lastMacChangeCount = NSPasteboard.general.changeCount
            liveSyncTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
                self?.checkMacPasteboard()
            }
            // Coarse poll with tolerance so macOS coalesces wakeups.
            liveSyncTimer?.tolerance = 0.4
        } else {
            liveSyncTimer?.invalidate()
            liveSyncTimer = nil
        }
    }

    /// Syncs the watcher's changeCount after AppModel writes a Android-synced clip/image
    /// into NSPasteboard so the incoming payload is never bounced back as a Mac copy.
    func markLocalPasteboardChange() {
        lastMacChangeCount = NSPasteboard.general.changeCount
    }

    func checkMacPasteboard() {
        guard wantsPasteboardWatcher else { return }
        let currentCount = NSPasteboard.general.changeCount
        guard currentCount != lastMacChangeCount else { return }
        lastMacChangeCount = currentCount

        // Mirror live: native scrcpy clipboard owns Mac -> phone (text only).
        if isMirrorClipboardPaused {
            if let text = NSPasteboard.general.string(forType: .string)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                onMacClipWhileMirrorLive?(text)
            }
            return
        }

        if isLiveSyncing, syncClipboardImagesEnabled, let picked = Self.readPasteboardImage() {
            onMacImageDetected?(picked.data, picked.mimeType)
            return
        }

        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else { return }

        if isPasteboardNotificationEnabled {
            onMacClipCopied?(text)
        }

        guard isLiveSyncing, text != lastKnownClipText else { return }
        lastKnownClipText = text

        // Android screen off: keep the payload on the Mac until it can be pasted.
        if shouldHoldClipForPhone?() == true {
            onClipHeld?(text)
            return
        }

        let send: (String) -> Void = { [weak self] outgoing in
            guard let self else { return }
            self.writeClip(outgoing) { [weak self] result in
                if case .failure(let err) = result {
                    self?.onAutoWriteFailed?(outgoing, err)
                }
            }
        }
        if let prepareOutgoingClip {
            prepareOutgoingClip(text, send)
        } else {
            send(text)
        }
    }

    /// Reads the lightest available image representation from NSPasteboard without forced transcoding.
    static func readPasteboardImage(maxBytes: Int = 12 * 1024 * 1024) -> (data: Data, mimeType: String)? {
        let pb = NSPasteboard.general
        guard let types = pb.types else { return nil }
        let jpegType = NSPasteboard.PasteboardType("public.jpeg")

        if types.contains(.png), let data = pb.data(forType: .png), !data.isEmpty, data.count <= maxBytes {
            return (data, "image/png")
        }
        if types.contains(jpegType), let data = pb.data(forType: jpegType), !data.isEmpty, data.count <= maxBytes {
            return (data, "image/jpeg")
        }
        if types.contains(.tiff), let data = pb.data(forType: .tiff), !data.isEmpty, data.count <= maxBytes * 3 {
            return (data, "image/tiff")
        }
        return nil
    }
}

extension BleLink {
    /// Reads the live PSM on each call, so a restarted phone listen socket is
    /// picked up instead of pinning a dead channel captured at subscription time.
    func makeL2capFetcher() -> ((String) async -> Data?)? {
        return { [weak self] path in
            guard let self, let psm = await self.ensureL2capPsm() else { return nil }
            return await self.fetchViaL2cap(psm: psm, path: path)
        }
    }
}
