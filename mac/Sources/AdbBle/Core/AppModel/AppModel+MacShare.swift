import Foundation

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
    var macShareListingTTL: TimeInterval { macShareGate.screenOn ? 15 : 3 }

    /// Single entry point for phone screen state (telemetry/disconnect).
    func setMacSharePhoneScreen(_ on: Bool) {
        macShareGate.screenOn = on
        macShareServer?.listingCacheTTL = on ? 15 : 3
    }

    /// Start/stop to match (toggle && BLE connected). Called from the
    /// toggle didSet and from GATT status changes — nowhere else decides.
    func syncMacShare() {
        if macShareEnabled, isGattConnected {
            startMacShare()
        } else {
            stopMacShare()
        }
    }

    func startMacShare() {
        guard macShareServer == nil, !macShareStarting else { return }
        guard let ip = Self.localIPv4() else {
            macShareLastError = "No Wi-Fi address found."
            appendLog("mac share failed · no LAN IPv4")
            return
        }
        let customRoot = macShareScope == .custom
            ? macShareCustomPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            : nil
        if macShareScope == .custom, customRoot == nil {
            macShareLastError = "Pick a folder first."
            appendLog("mac share failed · custom folder not picked")
            return
        }
        macShareStarting = true
        macShareEpoch += 1
        let epoch = macShareEpoch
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
        let gate = macShareGate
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
            guard epoch == self.macShareEpoch else { server.stop(); return }
            self.macShareStarting = false
            guard started, self.macShareEnabled, self.isGattConnected,
                  self.macShareServer == nil else {
                if !started { self.macShareLastError = "Server did not start." }
                server.stop()
                return
            }
            self.macShareLastError = nil
            self.macShareServer = server
            self.macShareBindIP = ip
            self.macSharePublicURL = server.publicURL
            self.appendLog("mac share · \(server.publicURL ?? "")")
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

    func refreshMacShareGate() {
        macShareGate.blocked = macShareRequireUnlocked && screenLockedProvider()
    }

    func setMacShareScreenLocked(_ locked: Bool) {
        macShareGate.blocked = macShareRequireUnlocked && locked
    }

    /// Push endpoint + credentials to the phone (CB06 0x18). The phone
    /// shows a quiet notification with Copy Host / Copy Password actions.
    func sendMacShareToPhone() {
        guard let server = macShareServer, let ip = macShareBindIP, isGattConnected else { return }
        ble.writeNotifCommand(opcode: BleProtocol.notifOpMacShare, body: [
            "ip": ip,
            "port": Int(server.port),
            "user": macShareUser,
            "pass": macShareToken
        ])
        appendLog("mac share sent to phone · \(ip):\(server.port)")
    }

    /// First non-loopback IPv4, preferring en0 (built-in Wi-Fi) then en1.
    static func localIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            pointer = current.pointee.ifa_next
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            guard ip != "127.0.0.1" else { continue }
            if name == "en0" { return ip }
            if name == "en1", fallback == nil { fallback = ip }
            if fallback == nil { fallback = ip }
        }
        return fallback
    }
}
