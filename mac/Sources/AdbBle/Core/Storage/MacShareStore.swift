import Foundation
import Network
import Observation

/// Lock-screen gate shared with the WebDAV queue. Store state is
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

@Observable
final class MacShareStore {
    struct Dependencies {
        let isGattConnected: () -> Bool
        let macShareEnabled: () -> Bool
        let macShareScopeRaw: () -> String
        let macShareCustomPath: () -> String?
        let macShareReadOnly: () -> Bool
        let macShareRequireUnlocked: () -> Bool
        let macSharePort: () -> Int
        let macShareToken: () -> String
        let isScreenLocked: () -> Bool
        let sendMacShareFrame: ([String: Any]) -> Void
        let log: (String) -> Void
    }

    var macSharePublicURL: String?
    var macShareLastError: String?
    @ObservationIgnored var macShareServer: WebDavServer?
    @ObservationIgnored var macShareStarting = false
    @ObservationIgnored var macShareBindIP: String?
    @ObservationIgnored var macShareLastPushedHost: String?
    @ObservationIgnored let macSharePathMonitor = NWPathMonitor()
    @ObservationIgnored var macShareEpoch = 0
    @ObservationIgnored let macShareGate = MacShareGate()
    @ObservationIgnored private var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var macShareScope: LocalMacFs.Scope {
        LocalMacFs.Scope(rawValue: dependencies?.macShareScopeRaw() ?? "") ?? .curated
    }

    var macShareUser: String { "adbble" }

    /// Listing cache seconds: 15 while phone screen open, 3 otherwise.
    var macShareListingTTL: TimeInterval { macShareGate.screenOn ? 15 : 3 }

    /// Single entry point for phone screen state (telemetry/disconnect).
    func setMacSharePhoneScreen(_ on: Bool) {
        macShareGate.screenOn = on
        macShareServer?.listingCacheTTL = on ? 15 : 3
    }

    /// Start/stop to match (toggle && BLE connected). Called from the
    /// toggle didSet and from GATT status changes — nowhere else decides.
    func syncMacShare() {
        guard let dependencies else { return }
        if dependencies.macShareEnabled(), dependencies.isGattConnected() {
            startMacShare()
        } else {
            stopMacShare()
        }
    }

    func startMacShare() {
        guard let dependencies, macShareServer == nil, !macShareStarting else { return }
        guard let ip = MacStreamServer.lanIPv4() else {
            macShareLastError = "No Wi-Fi address found."
            dependencies.log("mac share failed · no LAN IPv4")
            return
        }
        let customRoot = macShareScope == .custom
            ? dependencies.macShareCustomPath().map { URL(fileURLWithPath: $0, isDirectory: true) }
            : nil
        if macShareScope == .custom, customRoot == nil {
            macShareLastError = "Pick a folder first."
            dependencies.log("mac share failed · custom folder not picked")
            return
        }
        macShareStarting = true
        macShareEpoch += 1
        let epoch = macShareEpoch
        let backend = LocalMacFs(scope: macShareScope, customRoot: customRoot)
        let server = WebDavServer(
            backend: backend, bindIP: ip,
            preferredPort: UInt16(clamping: dependencies.macSharePort()), rootName: "Mac")
        let credential = Data("\(macShareUser):\(dependencies.macShareToken())".utf8).base64EncodedString()
        server.requiredAuth = "Basic \(credential)"
        server.isReadOnly = dependencies.macShareReadOnly()
        // 15s listing cache while phone screen open (slow polls), 3s else.
        // Serving never gated on phone screen: updatePhoneScreenState flips TTL.
        server.listingCacheTTL = macShareListingTTL
        let gate = macShareGate
        server.isBlocked = { gate.blocked }
        server.onLog = { [weak self] line in
            DispatchQueue.main.async { self?.dependencies?.log(line) }
        }
        // Listener start waits on a semaphore; never block the main thread.
        Task { @MainActor [weak self] in
            let started = await Task.detached(priority: .userInitiated) { () -> Bool in
                do { try server.start(); return true } catch { return false }
            }.value
            guard let self else { server.stop(); return }
            // Stale attempt (stopped or superseded): newer attempt owns
            // macShareStarting, so leave the flag for it.
            guard epoch == self.macShareEpoch else { server.stop(); return }
            self.macShareStarting = false
            guard started,
                  dependencies.macShareEnabled(),
                  dependencies.isGattConnected(),
                  self.macShareServer == nil else {
                if !started { self.macShareLastError = "Server did not start." }
                server.stop()
                return
            }
            self.macShareLastError = nil
            self.macShareServer = server
            self.macShareBindIP = ip
            self.macSharePublicURL = server.publicURL
            dependencies.log("mac share · \(server.publicURL ?? "")")
            // Endpoint changed since the phone last heard from us (or never
            // heard): re-push so its Copy Host card carries the live IP.
            if Self.macShareNeedsPush(host: ip, lastPushedHost: self.macShareLastPushedHost) {
                self.sendMacShareToPhone()
            }
        }
    }

    func stopMacShare() {
        macShareEpoch += 1
        macShareStarting = false
        macShareServer?.stop()
        macShareServer = nil
        macShareBindIP = nil
        macSharePublicURL = nil
    }

    func restartMacShareIfServing() {
        guard macShareServer != nil || macShareStarting else { return }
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
        macSharePathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleMacSharePathChange() }
        }
        macSharePathMonitor.start(queue: DispatchQueue(label: "in.sj010.adbble.macsharepath", qos: .utility))
    }

    func handleMacSharePathChange() {
        guard macShareServer != nil || macShareStarting else { return }
        // During a start, bind IP is set only on completion; a path flap in
        // that window restarts once and the epoch guard drops the stale try.
        let boundIP = macShareServer != nil ? macShareBindIP : nil
        guard Self.macShareNeedsRebind(boundIP: boundIP, currentIP: MacStreamServer.lanIPv4()) else { return }
        dependencies?.log("mac share · LAN IPv4 changed, rebinding")
        restartMacShareIfServing()
    }

    func refreshMacShareGate() {
        guard let dependencies else { return }
        macShareGate.blocked = dependencies.macShareRequireUnlocked() && dependencies.isScreenLocked()
    }

    func setMacShareScreenLocked(_ locked: Bool) {
        guard let dependencies else { return }
        macShareGate.blocked = dependencies.macShareRequireUnlocked() && locked
    }

    /// Push endpoint + credentials to the phone (CB06 0x1B). The phone
    /// shows a quiet notification with Copy Host / Copy Password actions.
    func sendMacShareToPhone() {
        guard let dependencies,
              let server = macShareServer,
              let ip = macShareBindIP,
              dependencies.isGattConnected() else { return }
        dependencies.sendMacShareFrame([
            "ip": ip,
            "port": Int(server.port),
            "user": macShareUser,
            "pass": dependencies.macShareToken()
        ])
        macShareLastPushedHost = ip
        dependencies.log("mac share sent to phone · \(ip):\(server.port)")
    }
}
