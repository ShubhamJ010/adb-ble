import Foundation
import Network

/// Lock-screen gate shared with the WebDAV queue. AppModel state is
/// main-thread only, so the flag the server reads lives behind a lock.
final class MacShareGate {
    private let lock = NSLock()
    private var _blocked = false
    private var _screenOn = true
    var blocked: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _blocked }
        set { lock.lock(); _blocked = newValue; lock.unlock() }
    }
    /// Phone screen state, mirrored from `updatePhoneScreenState`.
    /// Defaults true: unknown allows until the first telemetry report.
    var screenOn: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _screenOn }
        set { lock.lock(); _screenOn = newValue; lock.unlock() }
    }
}

extension AppModel {

    var macShareScope: LocalMacFs.Scope {
        LocalMacFs.Scope(rawValue: macShareScopeRaw) ?? .curated
    }

    var macShareUser: String { "adbble" }

    /// Listing cache seconds: 15 while phone screen open, 3 otherwise.
    var macShareListingTTL: TimeInterval { macShare.macShareGate.screenOn ? 15 : 3 }

    /// Single entry point for phone screen state (telemetry/disconnect).
    func setMacSharePhoneScreen(_ on: Bool) {
        macShare.macShareGate.screenOn = on
        macShare.macShareServer?.listingCacheTTL = on ? 15 : 3
    }

    /// Start/stop to match (toggle && BLE connected). Called from the
    /// toggle didSet and from GATT status changes — nowhere else decides.
    func syncMacShare() {
        if macShareEnabled, link.isGattConnected {
            startMacShare()
        } else {
            stopMacShare()
        }
    }

    func startMacShare() {
        guard macShare.macShareServer == nil, !macShare.macShareStarting else { return }
        guard let ip = MacStreamServer.lanIPv4() else {
            macShare.macShareLastError = "No Wi-Fi address found."
            appendLog("mac share failed · no LAN IPv4")
            return
        }
        let customRoot = macShareScope == .custom
            ? macShareCustomPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            : nil
        if macShareScope == .custom, customRoot == nil {
            macShare.macShareLastError = "Pick a folder first."
            appendLog("mac share failed · custom folder not picked")
            return
        }
        macShare.macShareStarting = true
        macShare.macShareEpoch += 1
        let epoch = macShare.macShareEpoch
        let backend = LocalMacFs(scope: macShareScope, customRoot: customRoot)
        let server = WebDavServer(
            backend: backend, bindIP: ip,
            preferredPort: UInt16(clamping: macSharePort), rootName: "Mac")
        let credential = Data("\(macShareUser):\(macShareToken)".utf8).base64EncodedString()
        server.requiredAuth = "Basic \(credential)"
        server.isReadOnly = macShareReadOnly
        // 15s listing cache while phone screen open (slow polls), 3s else.
        // Serving never gated on phone screen: updatePhoneScreenState flips TTL.
        server.listingCacheTTL = macShareListingTTL
        let gate = macShare.macShareGate
        server.isBlocked = { gate.blocked }
        server.onLog = { [weak self] line in
            DispatchQueue.main.async { self?.appendLog(line) }
        }
        // Listener start waits on a semaphore; never block the main thread.
        Task { @MainActor [weak self] in
            let started = await Task.detached(priority: .userInitiated) { () -> Bool in
                do { try server.start(); return true } catch { return false }
            }.value
            guard let self else { server.stop(); return }
            // Stale attempt (stopped or superseded): newer attempt owns
            // macShareStarting, so leave the flag for it.
            guard epoch == self.macShare.macShareEpoch else { server.stop(); return }
            self.macShare.macShareStarting = false
            guard started, self.macShareEnabled, self.link.isGattConnected,
                  self.macShare.macShareServer == nil else {
                if !started { self.macShare.macShareLastError = "Server did not start." }
                server.stop()
                return
            }
            self.macShare.macShareLastError = nil
            self.macShare.macShareServer = server
            self.macShare.macShareBindIP = ip
            self.macShare.macSharePublicURL = server.publicURL
            self.appendLog("mac share · \(server.publicURL ?? "")")
            // Endpoint changed since the phone last heard from us (or never
            // heard): re-push so its Copy Host card carries the live IP.
            if Self.macShareNeedsPush(host: ip, lastPushedHost: self.macShare.macShareLastPushedHost) {
                self.sendMacShareToPhone()
            }
        }
    }

    func stopMacShare() {
        macShare.macShareEpoch += 1
        macShare.macShareStarting = false
        macShare.macShareServer?.stop()
        macShare.macShareServer = nil
        macShare.macShareBindIP = nil
        macShare.macSharePublicURL = nil
    }

    func restartMacShareIfServing() {
        guard macShare.macShareServer != nil || macShare.macShareStarting else { return }
        stopMacShare()
        syncMacShare()
    }

    /// True when the phone still holds an older endpoint: push on start.
    static func macShareNeedsPush(host: String?, lastPushedHost: String?) -> Bool {
        guard let host else { return false }
        return host != lastPushedHost
    }


    /// True when the listener's bound IP no longer matches the Mac's LAN IP.
    static func macShareNeedsRebind(boundIP: String?, currentIP: String?) -> Bool {
        guard let currentIP else { return false }
        return currentIP != boundIP
    }

    /// The listener binds one specific LAN IP (not 0.0.0.0), so a DHCP
    /// renewal/roam silently strands it on the old address while the UI
    /// keeps showing the stale URL. Watch the path and rebind through the
    /// same restart the scope picker uses; the start completion then
    /// re-pushes the new endpoint to the phone.
    func observeMacSharePath() {
        macShare.macSharePathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleMacSharePathChange() }
        }
        macShare.macSharePathMonitor.start(queue: DispatchQueue(label: "in.sj010.adbble.macsharepath", qos: .utility))
    }

    func handleMacSharePathChange() {
        guard macShare.macShareServer != nil || macShare.macShareStarting else { return }
        // During a start, bind IP is set only on completion; a path flap in
        // that window restarts once and the epoch guard drops the stale try.
        let boundIP = macShare.macShareServer != nil ? macShare.macShareBindIP : nil
        guard Self.macShareNeedsRebind(boundIP: boundIP, currentIP: MacStreamServer.lanIPv4()) else { return }
        appendLog("mac share · LAN IPv4 changed, rebinding")
        restartMacShareIfServing()
    }

    func refreshMacShareGate() {
        macShare.macShareGate.blocked = macShareRequireUnlocked && control.screenLockedProvider()
    }

    func setMacShareScreenLocked(_ locked: Bool) {
        macShare.macShareGate.blocked = macShareRequireUnlocked && locked
    }

    /// Push endpoint + credentials to the phone (CB06 0x1B). The phone
    /// shows a quiet notification with Copy Host / Copy Password actions.
    func sendMacShareToPhone() {
        guard let server = macShare.macShareServer, let ip = macShare.macShareBindIP, link.isGattConnected else { return }
        ble.writeNotifCommand(opcode: BleProtocol.notifOpMacShare, body: [
            "ip": ip,
            "port": Int(server.port),
            "user": macShareUser,
            "pass": macShareToken
        ])
        macShare.macShareLastPushedHost = ip
        appendLog("mac share sent to phone · \(ip):\(server.port)")
    }
}
