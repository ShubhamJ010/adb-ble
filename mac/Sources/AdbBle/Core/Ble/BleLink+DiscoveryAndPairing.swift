import AppKit
import CoreBluetooth
import Foundation

extension BleLink {
    func beginDiscovery(_ p: CBPeripheral) {
        cancelConnectionTimeouts()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isGattConnected else { return }
            self.invalidateDeadLink(reason: "GATT discovery timeout")
            self.failAllPendingQueues(with: BleError.characteristicNotFound)
        }
        discoveryTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: work)
        p.discoverServices([BleProtocol.clipboardService])
    }

    func cancelConnectionTimeouts() {
        connectTimeoutWork?.cancel()
        connectTimeoutWork = nil
        discoveryTimeoutWork?.cancel()
        discoveryTimeoutWork = nil
    }

    /// macOS keeps a bond the Android no longer has after a reinstall, and then
    /// every connect dies with "Peer removed pairing information". CoreBluetooth
    /// cannot forget it. `blueutil` can, when it is installed; otherwise the log
    /// says what to clear by hand in System Settings > Bluetooth.
    func recoverStalePairing(if error: Error?, peripheral: CBPeripheral) {
        guard let error,
              error.localizedDescription.localizedCaseInsensitiveContains("removed pairing information")
        else { return }
        if let last = stalePairingResetAt, Date().timeIntervalSince(last) < 30 { return }
        guard let name = peripheral.name, !name.isEmpty else { return }
        stalePairingResetAt = Date()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let cleared = Self.unpairSystemDevice(named: name)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard let self else { return }
                PersistentLogStore.shared.log(
                    cleared
                        ? "ble pairing cleared · \(name), retrying"
                        : "ble pairing stale · forget \(name) in System Settings > Bluetooth"
                )
                self.central?.connect(peripheral, options: nil)
            }
        }
    }

    /// Removes a system Bluetooth pairing through `blueutil`, which is the only
    /// local tool with an unpair command. Returns false when it is unavailable
    /// or no device matches the advertised name.
    static func unpairSystemDevice(named name: String) -> Bool {
        let candidateTools = ["/opt/homebrew/bin/blueutil", "/usr/local/bin/blueutil"]
        guard let tool = candidateTools.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { return false }

        let list = Process()
        list.executableURL = URL(fileURLWithPath: tool)
        list.arguments = ["--paired"]
        let output = Pipe()
        list.standardOutput = output
        list.standardError = FileHandle.nullDevice
        do { try list.run() } catch { return false }
        list.waitUntilExit()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)

        for line in text.split(separator: "\n") {
            guard line.contains("name: \"\(name)\"") else { continue }
            let parts = line.components(separatedBy: "address: ")
            guard parts.count > 1,
                  let address = parts[1].split(separator: ",").first
            else { continue }

            let unpair = Process()
            unpair.executableURL = URL(fileURLWithPath: tool)
            unpair.arguments = ["--unpair", address.trimmingCharacters(in: .whitespaces)]
            unpair.standardOutput = FileHandle.nullDevice
            unpair.standardError = FileHandle.nullDevice
            do { try unpair.run() } catch { continue }
            unpair.waitUntilExit()
            return unpair.terminationStatus == 0
        }
        return false
    }

    // MARK: - GATT Keepalive

    /// Pings CB04 with the no-op opcode the Android already ignores. Any ack
    /// proves the ATT link is alive; three silent pings mean it is half-open.
    func startKeepalive() {
        stopKeepalive()
        let timer = Timer(timeInterval: Self.keepaliveInterval, repeats: true) { [weak self] _ in
            self?.sendKeepalive()
        }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        keepaliveTimer = timer
    }

    func stopKeepalive() {
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
        keepaliveTimeoutWork?.cancel()
        keepaliveTimeoutWork = nil
        keepaliveInFlight = false
        keepaliveMisses = 0
    }

    func sendKeepalive() {
        guard !keepaliveInFlight,
              let char = charControl,
              let p = activePeripheral,
              p.state == .connected
        else { return }

        keepaliveInFlight = true
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.keepaliveInFlight else { return }
            self.keepaliveInFlight = false
            self.registerKeepaliveMiss()
        }
        keepaliveTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keepaliveTimeout, execute: work)
        p.writeValue(Data([Self.keepaliveOpcode]), for: char, type: .withResponse)
    }

    func noteKeepaliveSuccess() {
        keepaliveMisses = 0
        guard keepaliveInFlight else { return }
        keepaliveInFlight = false
        keepaliveTimeoutWork?.cancel()
        keepaliveTimeoutWork = nil
    }

    func noteKeepaliveFailure() {
        guard keepaliveInFlight else { return }
        keepaliveInFlight = false
        keepaliveTimeoutWork?.cancel()
        keepaliveTimeoutWork = nil
        registerKeepaliveMiss()
    }

    func registerKeepaliveMiss() {
        keepaliveMisses += 1
        guard keepaliveMisses >= Self.keepaliveMaxMisses else { return }
        invalidateDeadLink(reason: "keepalive timeout")
    }

    // MARK: - Link ops

    /// The characteristic plus a peripheral that is connected right now. Nil
    /// means the phone is away: nothing is written, nothing is queued.
    func live<T: CBCharacteristic>(
        _ keyPath: KeyPath<BleLink, T?>
    ) -> (peripheral: CBPeripheral, char: T)? {
        guard let char = self[keyPath: keyPath], let peripheral = activePeripheral,
              peripheral.state == .connected
        else { return nil }
        return (peripheral, char)
    }

    /// Best-effort write on the current link.
    func writeIfLive<T: CBCharacteristic>(
        _ keyPath: KeyPath<BleLink, T?>, _ payload: Data
    ) {
        guard let link = live(keyPath) else { return }
        link.peripheral.writeValue(payload, for: link.char, type: .withResponse)
    }

    enum LinkOp {
        case write(Data)
        case read
    }

    /// Connect if needed, park the reply, then act. The one shape for every
    /// request/reply op, so connection and missing-characteristic failures share
    /// one exit and no caller repeats the connect callback dance.
    func linkOp<T: CBCharacteristic, Reply>(
        _ keyPath: KeyPath<BleLink, T?>,
        park parkKey: WritableKeyPath<BleLink, PendingQueue<Reply>>,
        _ op: LinkOp,
        deadline: TimeInterval,
        timeout: String,
        invalidatesLink: Bool = false,
        connectTimeout: TimeInterval = 8.0,
        completion: @escaping (Result<Reply, Error>) -> Void
    ) {
        ensureGattConnected(timeout: connectTimeout) { [weak self] result in
            guard let self else { return }
            if case .failure(let error) = result {
                completion(.failure(error))
                return
            }
            guard let link = self.live(keyPath) else {
                completion(.failure(BleError.characteristicNotFound))
                return
            }
            self.park(parkKey, completion: completion, deadline: deadline, timeout: timeout,
                      invalidatesLink: invalidatesLink)
            switch op {
            case .write(let payload):
                link.peripheral.writeValue(payload, for: link.char, type: .withResponse)
            case .read:
                link.peripheral.readValue(for: link.char)
            }
        }
    }

    // MARK: - Clipboard Operations

    func readLatestClip(completion: @escaping (Result<ClipTextEnvelope, Error>) -> Void) {
        // Background sync read: a slow reply (screen off) must not tear
        // down an otherwise healthy link right after connect.
        linkOp(\.charLatest, park: \.pendingReadLatest, .read, deadline: 4,
               timeout: "reading clipboard", invalidatesLink: false, completion: completion)
    }

    func writeClip(_ text: String, completion: @escaping (Result<Void, Error>) -> Void) {
        guard !text.isEmpty else {
            completion(.success(()))
            return
        }
        guard let data = text.data(using: .utf8) else {
            completion(.failure(BleError.writeFailed("Encoding error")))
            return
        }
        lastKnownClipText = text
        onClipPushed?(text)
        linkOp(\.charWrite, park: \.pendingWrite, .write(data), deadline: 4,
               timeout: "writing clipboard", invalidatesLink: true, completion: completion)
    }

    // MARK: - ADB (CB04)

    /// Sends the pair token on the current link. Called once per connection and
    /// again after setup writes a new token to the Android.
    func writePairToken() {
        guard let token = pairToken, !token.isEmpty,
              let char = charControl,
              let peripheral = activePeripheral,
              peripheral.state == .connected
        else { return }
        var payload = Data([BleProtocol.adbOpPair])
        payload.append(token)
        pairWriteInFlight = true
        peripheral.writeValue(payload, for: char, type: .withResponse)
    }

    /// ATT insufficient-authentication check that does not depend on Swift
    /// error-enum bridging of the NSError CoreBluetooth delivers.
    static func isInsufficientAuthError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == CBATTErrorDomain
            && ns.code == CBATTError.insufficientAuthentication.rawValue
    }

    /// Throttled pair-token re-send for auth-rejection recovery paths.
    func retryPairToken() {
        let now = Date()
        if lastPairRetryAt.map({ now.timeIntervalSince($0) >= 2 }) ?? true {
            lastPairRetryAt = now
            writePairToken()
        }
    }

    /// After a successful pair-token write the Android accepts CCCD
    /// subscribes, so re-assert every subscription discovery made. A
    /// subscribe issued before the proof landed was rejected phone-side
    /// and CoreBluetooth never retries it; without this, CB04 replies
    /// (storage endpoint, ADB snapshot, share manifest) are sent to an
    /// empty subscriber set on the Android and vanish, hanging every
    /// control op until its timeout while pre-auth keepalive pings keep
    /// the link looking alive.
    func reassertSubscriptionsAfterPair(_ peripheral: CBPeripheral) {
        if let char = charControl {
            peripheral.setNotifyValue(true, for: char)
        }
        if let char = charLatest, isLiveSyncing || isClipboardNotifySubscribed {
            peripheral.setNotifyValue(true, for: char)
        }
        if let char = charImage {
            peripheral.setNotifyValue(true, for: char)
        }
        if let char = charTelemetry {
            peripheral.setNotifyValue(true, for: char)
        }
        if let char = charNotif, isNotifForwardSubscribed {
            peripheral.setNotifyValue(true, for: char)
        }
    }

    func refreshAdbState() {
        ensureGattConnected { [weak self] _ in
            self?.writeIfLive(\.charControl, Data([0x02]))
        }
    }

    func disableAdb() {
        writeIfLive(\.charControl, Data([0x03]))
    }

    func reportAdbConnectionState(_ connected: Bool) {
        writeIfLive(\.charControl, Data([connected ? 0x04 : 0x05]))
    }

    func reportMirrorState(_ live: Bool) {
        writeIfLive(\.charControl, Data([0x0C, live ? 0x01 : 0x00]))
    }

    func requestAdbPort(timeout: TimeInterval = 8, completion: @escaping (Result<(ip: String?, port: Int), Error>) -> Void) {
        linkOp(\.charControl, park: \.pendingAdbPort, .write(Data([0x01])), deadline: timeout,
               timeout: "requesting ADB port from Android", connectTimeout: timeout,
               completion: completion)
    }

    func requestImagePushPort(completion: @escaping (Result<(port: Int, psm: Int), Error>) -> Void) {
        linkOp(\.charImage, park: \.pendingImagePort, .write(Data([0x02])), deadline: 8,
               timeout: "requesting image push port from Android", invalidatesLink: true,
               completion: completion)
    }

    // MARK: - Android storage (CB04 0x08/0x09)

    /// Asks the Android to open (or wake) its file server and returns its origin.
    func fsEndpoint() async throws -> (ip: String, port: Int, token: String) {
        try await withCheckedThrowingContinuation { continuation in
            writeFsStart { continuation.resume(with: $0) }
        }
    }

}
