import AppKit
import CoreBluetooth
import Foundation

/// BLE Error definitions for handshake and clipboard GATT communication.
enum BleError: LocalizedError {
    case bluetoothUnavailable
    case phoneNotFound
    case timeout(String)
    case disconnected
    case serviceNotFound
    case characteristicNotFound
    case writeFailed(String)
    case adbFailed(String)

    var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable:
            return "Bluetooth is not powered on"
        case .phoneNotFound:
            return "Android not found — ensure Bluetooth & AdbBle service active on Android"
        case .timeout(let op):
            return "Timeout during \(op)"
        case .disconnected:
            return "Disconnected from Android GATT server"
        case .serviceNotFound:
            return "Clipboard GATT service (CB00) not found on Android"
        case .characteristicNotFound:
            return "Required clipboard characteristic not found"
        case .writeFailed(let msg):
            return "Failed writing clipboard to Android: \(msg)"
        case .adbFailed(let msg):
            return msg
        }
    }
}

/// Manages all BLE operations:
/// 1. Scans for Android `ADB0` beacon (central-only; Android advertises low-power TX when disconnected).
/// 2. Connects to Android GATT Server for Clipboard service `CB00`.
/// 3. Reads latest clipboard (`CB01`), history dump (`CB02`), and writes clips (`CB03`).
/// 4. Subscribes to live clipboard notifications from Android (`CB01` notify).
final class BleHandshake: NSObject {
    // MARK: - Callbacks (always dispatched on main queue)

    var onEndpoint: ((Endpoint, Int, String?) -> Void)?
    var onTimeout: (() -> Void)?
    var onStateChange: ((CBManagerState) -> Void)?
    var onPhoneClipReceived: ((String) -> Void)?
    var onPhoneImageAvailable: ((_ port: Int, _ size: Int, _ sha256: String, _ psm: Int) -> Void)?
    var onImagePushPortReady: ((_ port: Int, _ psm: Int) -> Void)?
    var onMacImageDetected: ((_ data: Data, _ mimeType: String) -> Void)?
    var onMacClipCopied: ((String) -> Void)?
    var onClipPushed: ((String) -> Void)?
    /// True while the owner wants Mac→Android clips held locally instead of sent.
    var shouldHoldClipForPhone: (() -> Bool)?
    /// Hands a detected clip back to the owner so it can be held.
    var onClipHeld: ((String) -> Void)?
    var onAutoWriteFailed: ((String, Error) -> Void)?
    var onGattStatusChange: ((Bool) -> Void)?
    /// Fired when the GATT link drops while live sync is active. The owner decides
    /// whether to retry now, back off, or sleep.
    var onLinkLost: (() -> Void)?

    // CB06 Notification Forwarding callbacks (always on main queue)
    var onNotifConfigReceived: (([String: Any]) -> Void)?
    var onPhoneNotifReceived: (([String: Any]) -> Void)?
    var onPhoneNotifBatchReceived: (([[String: Any]]) -> Void)?
    var onPhoneNotifDelta: (([String: Any]) -> Void)?
    var onPhoneNotifRemoved: ((String) -> Void)?
    var onPhoneCallState: (([String: Any]) -> Void)?
    var onPhoneMediaState: (([String: Any]) -> Void)?
    /// Phone transport command for the Mac media mirror (frame 0x0E).
    var onMacMediaCommand: ((String) -> Void)?
    /// Phone ack: stream offer opened (false) or dismissed via Copy (true).
    var onStreamOpened: ((Bool) -> Void)?
    var onPhoneScreenState: ((Bool) -> Void)?
    var onPhoneBatteryAlert: ((Int, Bool) -> Void)?
    var onTelemetryReceived: ((DeviceTelemetry) -> Void)?
    var onAdbState: ((AdbState, String?) -> Void)?

    // MARK: - CoreBluetooth Objects

    private var central: CBCentralManager?
    private(set) var activePeripheral: CBPeripheral?

    // MARK: - GATT Characteristics

    private var charLatest: CBCharacteristic?
    private var charHistory: CBCharacteristic?
    private var charWrite: CBCharacteristic?
    private var charControl: CBCharacteristic?
    private var charImage: CBCharacteristic?
    private var charNotif: CBCharacteristic?
    private var charTelemetry: CBCharacteristic?

    // MARK: - State

    private(set) var isProbing = false
    /// Advertising/scanning actually started for the current probe.
    private var probeStarted = false
    private var probeTimeoutWork: DispatchWorkItem?
    private var pendingTimeout: TimeInterval = BleProtocol.defaultTimeout

    /// A quiet probe: failures are reported only through the completion handler,
    /// never as a user-facing timeout.
    private var isLinkProbe = false

    private(set) var isLiveSyncing = false
    private(set) var isPasteboardAlertEnabled = false
    /// Gates whether Mac pasteboard image changes are read & pushed.
    var syncClipboardImagesEnabled = true
    /// `CB01` is watched for alerts even when the two-way bridge is off.
    private(set) var isClipboardNotifySubscribed = false
    /// Android's pending Share Sheet count, pushed on `CB04` 0x0A (ADR-008).
    var onShareManifest: ((Int) -> Void)?
    /// Lazy subscription to `CB06` notification forwarding.
    private(set) var isNotifForwardSubscribed = false
    /// Chunk reassembly buffer for CB06 frames larger than ATT MTU.
    private var notifChunkBuffers: [UInt8: (total: Int, chunks: [Int: Data])] = [:]
    /// Name handshake is per connection, not per characteristic discovery.
    private var didSendMacName = false
    /// Last time a stale system pairing was removed, to avoid thrashing.
    private var stalePairingResetAt: Date?
    /// Pending L2CAP CoC opens, keyed by PSM so a late reply resumes its own request.
    private struct PendingL2capOpen {
        let id: UUID
        let psm: CBL2CAPPSM
        let continuation: CheckedContinuation<CBL2CAPChannel?, Never>
    }
    private var pendingL2capOpens: [PendingL2capOpen] = []
    /// Android's active L2CAP PSM for the current GATT connection (0 when unavailable).
    private(set) var phoneL2capPsm: Int = 0
    /// 1-byte CB01 payload sent by Android when clip text exceeds ATT MTU / 512B.
    private static let clipOverflowMarker = Data([0x00])
    /// Automatically connects to Android GATT server when discovered
    var autoGattConnect = false
    /// Pair token written over ADB at setup. Sent on CB04 before any control
    /// write so a Android set up by this Mac ignores other machines.
    var pairToken: Data?
    private var lastPairRetryAt: Date?
    /// True between issuing a pair-token write and its ATT callback. On
    /// success, subscriptions are re-asserted (see reassertSubscriptionsAfterPair).
    private var pairWriteInFlight = false
    private var liveSyncTimer: Timer?
    private var lastMacChangeCount = NSPasteboard.general.changeCount
    private var lastKnownClipText: String = ""

    private struct PendingOp<T> {
        let id: UUID
        let completion: (Result<T, Error>) -> Void
        let workItem: DispatchWorkItem
    }

    // Queued callbacks
    private var connectCompletionQueue: [(Result<Void, Error>) -> Void] = []
    private var pendingReadLatestQueue: [PendingOp<String>] = []
    private var pendingReadHistoryQueue: [PendingOp<[String]>] = []
    private var pendingWriteQueue: [PendingOp<Void>] = []
    private var pendingAdbPortQueue: [PendingOp<(ip: String?, port: Int)>] = []
    private var pendingImagePortQueue: [PendingOp<(port: Int, psm: Int)>] = []
    private var pendingFsQueue: [PendingOp<(ip: String, port: Int, token: String)>] = []
    private var pendingInstallQueue: [PendingOp<Bool>] = []

    /// Deadline for the GATT connect phase (beacon seen → `didConnect`).
    private var connectTimeoutWork: DispatchWorkItem?
    /// Deadline for service/characteristic discovery (`didConnect` → characteristics).
    private var discoveryTimeoutWork: DispatchWorkItem?

    /// Liveness probe: a CB04 write is the only reliable way to learn that a
    /// half-open link is dead, because CoreBluetooth keeps reporting the
    /// peripheral as connected until the next write fails.
    private var keepaliveTimer: Timer?
    private var keepaliveTimeoutWork: DispatchWorkItem?
    private var keepaliveInFlight = false
    private var keepaliveMisses = 0
    private static let keepaliveInterval: TimeInterval = 12
    private static let keepaliveTimeout: TimeInterval = 4
    private static let keepaliveOpcode: UInt8 = 0x06
    private static let keepaliveMaxMisses = 2

    var isGattConnected: Bool {
        activePeripheral?.state == .connected && charLatest != nil && charWrite != nil
    }

    // MARK: - Lifecycle

    func prepare() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    // MARK: - ADB Beacon Scan

    func start(timeout: TimeInterval) {
        prepare()
        guard !isProbing else { return }
        isProbing = true
        probeStarted = false
        pendingTimeout = timeout

        guard let central else {
            isProbing = false
            failAllPendingQueues(with: BleError.bluetoothUnavailable)
            return
        }
        switch central.state {
        case .poweredOn:
            beginProbe()
        case .poweredOff, .unauthorized, .unsupported:
            isProbing = false
            failAllPendingQueues(with: BleError.bluetoothUnavailable)
        default:
            // Hold scan until central reports powered on.
            armProbeTimeout(with: BleError.bluetoothUnavailable)
        }
    }

    func stop() {
        isProbing = false
        probeStarted = false
        probeTimeoutWork?.cancel()
        probeTimeoutWork = nil
        central?.stopScan()
    }

    private func beginProbe() {
        guard isProbing, !probeStarted, let central, central.state == .poweredOn else { return }
        probeStarted = true

        central.scanForPeripherals(
            withServices: [BleProtocol.response],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )

        armProbeTimeout(with: BleError.phoneNotFound)
    }

    /// Arms the single probe deadline. It covers both the wait for the radios
    /// and the search for the Android's beacon.
    private func armProbeTimeout(with error: Error) {
        probeTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isProbing else { return }
            let wasLinkProbe = self.isLinkProbe
            self.stop()
            self.failAllPendingQueues(with: error)
            if !wasLinkProbe {
                self.onTimeout?()
            }
        }
        probeTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + pendingTimeout, execute: work)
    }

    // MARK: - Queue Cleanup

    private func failAllPendingQueues(with error: Error) {
        let connectCallbacks = connectCompletionQueue
        connectCompletionQueue.removeAll()
        connectCallbacks.forEach { $0(.failure(error)) }

        let readLatestOps = pendingReadLatestQueue
        pendingReadLatestQueue.removeAll()
        readLatestOps.forEach {
            $0.workItem.cancel()
            $0.completion(.failure(error))
        }

        let readHistoryOps = pendingReadHistoryQueue
        pendingReadHistoryQueue.removeAll()
        readHistoryOps.forEach {
            $0.workItem.cancel()
            $0.completion(.failure(error))
        }

        let writeOps = pendingWriteQueue
        pendingWriteQueue.removeAll()
        writeOps.forEach {
            $0.workItem.cancel()
            $0.completion(.failure(error))
        }

        let adbOps = pendingAdbPortQueue
        pendingAdbPortQueue.removeAll()
        adbOps.forEach {
            $0.workItem.cancel()
            $0.completion(.failure(error))
        }

        let imageOps = pendingImagePortQueue
        pendingImagePortQueue.removeAll()
        imageOps.forEach {
            $0.workItem.cancel()
            $0.completion(.failure(error))
        }

        let fsOps = pendingFsQueue
        pendingFsQueue.removeAll()
        fsOps.forEach {
            $0.workItem.cancel()
            $0.completion(.failure(error))
        }

        let installOps = pendingInstallQueue
        pendingInstallQueue.removeAll()
        installOps.forEach {
            $0.workItem.cancel()
            $0.completion(.failure(error))
        }
    }

    private func clearDiscoveredCharacteristics() {
        pairWriteInFlight = false
        charLatest = nil
        charHistory = nil
        charWrite = nil
        charControl = nil
        charImage = nil
        charNotif = nil
        charTelemetry = nil
        didSendMacName = false
        phoneL2capPsm = 0
        notifChunkBuffers.removeAll()
    }

    /// Tear down any dead, stale, or timed-out GATT connection cleanly so future
    /// operations discover and bind the active peripheral without hanging.
    func invalidateDeadLink(reason: String? = nil) {
        if let reason {
            PersistentLogStore.shared.log("ble link reset · \(reason)")
        }
        stopKeepalive()
        cancelConnectionTimeouts()
        if let p = activePeripheral {
            central?.cancelPeripheralConnection(p)
        }
        activePeripheral = nil
        clearDiscoveredCharacteristics()
        failPendingL2capOpens()
        onGattStatusChange?(false)
        if isLiveSyncing || isClipboardNotifySubscribed || isNotifForwardSubscribed || autoGattConnect {
            onLinkLost?()
        }
    }

    // MARK: - GATT Connection Management

    func ensureGattConnected(timeout: TimeInterval = 8.0, completion: @escaping (Result<Void, Error>) -> Void) {
        prepare()

        guard let central else {
            completion(.failure(BleError.bluetoothUnavailable))
            return
        }
        switch central.state {
        case .poweredOn:
            break
        case .unknown, .resetting:
            // Radio is still coming up; `start()` holds the probe until both
            // managers report powered on.
            break
        default:
            completion(.failure(BleError.bluetoothUnavailable))
            return
        }

        if isGattConnected {
            completion(.success(()))
            return
        }

        connectCompletionQueue.append(completion)

        // If peripheral is already connecting or discovering, let it proceed
        if let p = activePeripheral, p.state == .connecting {
            return
        }

        // 1. If peripheral is already connected at system level, discover services
        if central.state == .poweredOn {
            let connected = central.retrieveConnectedPeripherals(withServices: [BleProtocol.clipboardService])
            if let p = connected.first, p.state == .connected {
                bindAndConnectPeripheral(p)
                return
            }
        }

        if let p = activePeripheral, p.state == .connected {
            bindAndConnectPeripheral(p)
            return
        }

        // 2. Broadcast probe to wake Android and trigger connectable response beacon.
        // The probe, connect, and discovery phases each own a deadline (see
        // `armConnectTimeout`/`beginDiscovery`), so a late beacon can't eat the
        // budget a healthy connection needs to finish discovering.
        start(timeout: timeout)
    }

    /// Quiet reconnect used by Smart Always-On: probes for the Android without
    /// surfacing a timeout, then reports success/failure exactly once.
    func ensureAdaptiveLink(timeout: TimeInterval = 4.0, completion: ((Bool) -> Void)? = nil) {
        prepare()

        if isGattConnected {
            completion?(true)
            return
        }

        isLinkProbe = true
        ensureGattConnected(timeout: timeout) { [weak self] result in
            guard let self else { return }
            self.isLinkProbe = false
            switch result {
            case .success:
                completion?(true)
            case .failure:
                completion?(false)
            }
        }
    }

    func disconnectGatt() {
        invalidateDeadLink(reason: "explicit disconnect")
    }

    private func bindAndConnectPeripheral(_ p: CBPeripheral) {
        activePeripheral = p
        p.delegate = self
        if p.state == .connected {
            beginDiscovery(p)
        } else {
            connectPeripheral(p)
        }
    }

    /// Starts a GATT connection with its own deadline, so a connect that never
    /// completes fails the queued callbacks instead of hanging them.
    private func connectPeripheral(_ p: CBPeripheral) {
        armConnectTimeout()
        central?.connect(p, options: nil)
    }

    private func armConnectTimeout() {
        connectTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isGattConnected else { return }
            self.failAllPendingQueues(with: BleError.phoneNotFound)
            self.invalidateDeadLink(reason: "GATT connect timeout")
        }
        connectTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: work)
    }

    /// Discovery gets its own deadline once the peripheral connects; the probe
    /// and connect budgets are done at that point.
    private func beginDiscovery(_ p: CBPeripheral) {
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

    private func cancelConnectionTimeouts() {
        connectTimeoutWork?.cancel()
        connectTimeoutWork = nil
        discoveryTimeoutWork?.cancel()
        discoveryTimeoutWork = nil
    }

    /// macOS keeps a bond the Android no longer has after a reinstall, and then
    /// every connect dies with "Peer removed pairing information". CoreBluetooth
    /// cannot forget it. `blueutil` can, when it is installed; otherwise the log
    /// says what to clear by hand in System Settings > Bluetooth.
    private func recoverStalePairing(if error: Error?, peripheral: CBPeripheral) {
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
    private static func unpairSystemDevice(named name: String) -> Bool {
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
    /// proves the ATT link is alive; two silent pings mean it is half-open.
    private func startKeepalive() {
        stopKeepalive()
        let timer = Timer(timeInterval: Self.keepaliveInterval, repeats: true) { [weak self] _ in
            self?.sendKeepalive()
        }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        keepaliveTimer = timer
    }

    private func stopKeepalive() {
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
        keepaliveTimeoutWork?.cancel()
        keepaliveTimeoutWork = nil
        keepaliveInFlight = false
        keepaliveMisses = 0
    }

    private func sendKeepalive() {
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

    private func noteKeepaliveSuccess() {
        keepaliveMisses = 0
        guard keepaliveInFlight else { return }
        keepaliveInFlight = false
        keepaliveTimeoutWork?.cancel()
        keepaliveTimeoutWork = nil
    }

    private func noteKeepaliveFailure() {
        guard keepaliveInFlight else { return }
        keepaliveInFlight = false
        keepaliveTimeoutWork?.cancel()
        keepaliveTimeoutWork = nil
        registerKeepaliveMiss()
    }

    private func registerKeepaliveMiss() {
        keepaliveMisses += 1
        guard keepaliveMisses >= Self.keepaliveMaxMisses else { return }
        invalidateDeadLink(reason: "keepalive timeout")
    }

    // MARK: - Clipboard Operations

    func readLatestClip(completion: @escaping (Result<String, Error>) -> Void) {
        ensureGattConnected { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                completion(.failure(err))
            case .success:
                guard let char = self.charLatest, let p = self.activePeripheral else {
                    completion(.failure(BleError.characteristicNotFound))
                    return
                }
                let opId = UUID()
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    if let index = self.pendingReadLatestQueue.firstIndex(where: { $0.id == opId }) {
                        let op = self.pendingReadLatestQueue.remove(at: index)
                        self.invalidateDeadLink(reason: "timeout reading clipboard")
                        op.completion(.failure(BleError.timeout("reading clipboard")))
                    }
                }
                let op = PendingOp(id: opId, completion: completion, workItem: workItem)
                self.pendingReadLatestQueue.append(op)
                p.readValue(for: char)
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: workItem)
            }
        }
    }

    func readHistory(completion: @escaping (Result<[String], Error>) -> Void) {
        ensureGattConnected { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                completion(.failure(err))
            case .success:
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let raw = await self.fetchTextViaL2cap(path: "/clip/history") {
                        completion(.success(Self.parseHistoryLines(raw)))
                        return
                    }
                    self.readHistoryViaGatt(completion: completion)
                }
            }
        }
    }

    private func readHistoryViaGatt(completion: @escaping (Result<[String], Error>) -> Void) {
        guard let char = charHistory, let p = activePeripheral else {
            completion(.failure(BleError.characteristicNotFound))
            return
        }
        let opId = UUID()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let index = self.pendingReadHistoryQueue.firstIndex(where: { $0.id == opId }) {
                let op = self.pendingReadHistoryQueue.remove(at: index)
                self.invalidateDeadLink(reason: "timeout reading history")
                op.completion(.failure(BleError.timeout("reading history")))
            }
        }
        let op = PendingOp(id: opId, completion: completion, workItem: workItem)
        pendingReadHistoryQueue.append(op)
        p.readValue(for: char)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: workItem)
    }

    static func parseHistoryLines(_ raw: String) -> [String] {
        raw.components(separatedBy: "\u{1E}")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "[Empty]" }
    }


    func writeClip(_ text: String, completion: @escaping (Result<Void, Error>) -> Void) {
        guard !text.isEmpty else {
            completion(.success(()))
            return
        }
        ensureGattConnected { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                completion(.failure(err))
            case .success:
                guard let char = self.charWrite, let p = self.activePeripheral else {
                    completion(.failure(BleError.characteristicNotFound))
                    return
                }
                guard let data = text.data(using: .utf8) else {
                    completion(.failure(BleError.writeFailed("Encoding error")))
                    return
                }
                self.lastKnownClipText = text
                self.onClipPushed?(text)

                let opId = UUID()
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    if let index = self.pendingWriteQueue.firstIndex(where: { $0.id == opId }) {
                        let op = self.pendingWriteQueue.remove(at: index)
                        self.invalidateDeadLink(reason: "timeout writing clipboard")
                        op.completion(.failure(BleError.timeout("writing clipboard")))
                    }
                }
                let op = PendingOp(id: opId, completion: completion, workItem: workItem)
                self.pendingWriteQueue.append(op)
                p.writeValue(data, for: char, type: .withResponse)
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: workItem)
            }
        }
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
    private func retryPairToken() {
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
    private func reassertSubscriptionsAfterPair(_ peripheral: CBPeripheral) {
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
        ensureGattConnected { [weak self] result in
            guard let self, case .success = result,
                  let char = self.charControl, let p = self.activePeripheral
            else { return }
            p.writeValue(Data([0x02]), for: char, type: .withResponse)
        }
    }

    func disableAdb() {
        guard let char = charControl, let p = activePeripheral, p.state == .connected else { return }
        p.writeValue(Data([0x03]), for: char, type: .withResponse)
    }

    func reportAdbConnectionState(_ connected: Bool) {
        guard let char = charControl, let p = activePeripheral, p.state == .connected else { return }
        p.writeValue(Data([connected ? 0x04 : 0x05]), for: char, type: .withResponse)
    }

    func requestAdbPort(timeout: TimeInterval = 8, completion: @escaping (Result<(ip: String?, port: Int), Error>) -> Void) {
        ensureGattConnected(timeout: timeout) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                completion(.failure(err))
            case .success:
                guard let char = self.charControl, let p = self.activePeripheral else {
                    completion(.failure(BleError.characteristicNotFound))
                    return
                }
                let opId = UUID()
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    if let index = self.pendingAdbPortQueue.firstIndex(where: { $0.id == opId }) {
                        let op = self.pendingAdbPortQueue.remove(at: index)
                        op.completion(.failure(BleError.timeout("requesting ADB port from Android")))
                    }
                }
                let op = PendingOp(id: opId, completion: completion, workItem: workItem)
                self.pendingAdbPortQueue.append(op)
                p.writeValue(Data([0x01]), for: char, type: .withResponse)
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: workItem)
            }
        }
    }

    func requestImagePushPort(completion: @escaping (Result<(port: Int, psm: Int), Error>) -> Void) {
        ensureGattConnected { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                completion(.failure(err))
            case .success:
                guard let char = self.charImage, let p = self.activePeripheral else {
                    completion(.failure(BleError.characteristicNotFound))
                    return
                }
                let opId = UUID()
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    if let index = self.pendingImagePortQueue.firstIndex(where: { $0.id == opId }) {
                        let op = self.pendingImagePortQueue.remove(at: index)
                        self.invalidateDeadLink(reason: "timeout requesting image push port")
                        op.completion(.failure(BleError.timeout("requesting image push port from Android")))
                    }
                }
                let op = PendingOp(id: opId, completion: completion, workItem: workItem)
                self.pendingImagePortQueue.append(op)
                p.writeValue(Data([0x02]), for: char, type: .withResponse)
                DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: workItem)
            }
        }
    }

    // MARK: - Android storage (CB04 0x08/0x09)

    /// Asks the Android to open (or wake) its file server and returns its origin.
    func fsEndpoint() async throws -> (ip: String, port: Int, token: String) {
        try await withCheckedThrowingContinuation { continuation in
            writeFsStart { continuation.resume(with: $0) }
        }
    }

    private func writeFsStart(completion: @escaping (Result<(ip: String, port: Int, token: String), Error>) -> Void) {
        ensureGattConnected { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success:
                guard let char = self.charControl, let p = self.activePeripheral else {
                    completion(.failure(BleError.characteristicNotFound))
                    return
                }
                let opId = UUID()
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    if let index = self.pendingFsQueue.firstIndex(where: { $0.id == opId }) {
                        let op = self.pendingFsQueue.remove(at: index)
                        op.completion(.failure(BleError.timeout("opening Android storage")))
                    }
                }
                self.pendingFsQueue.append(PendingOp(id: opId, completion: completion, workItem: workItem))
                p.writeValue(Data([BleProtocol.fsOpStart]), for: char, type: .withResponse)
                DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: workItem)
            }
        }
    }

    /// Asks the Android to install an APK it already holds at a
    /// `/sdcard`-relative path (transfer-layer install, CB04 0x0B). The
    /// Android installs via Shizuku `pm install` and replies on CB04.
    func installApkAtPath(_ path: String) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            writeInstallApk(path: path) { continuation.resume(with: $0) }
        }
    }

    private func writeInstallApk(
        path: String,
        completion: @escaping (Result<Bool, Error>) -> Void
    ) {
        ensureGattConnected { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success:
                guard let char = self.charControl, let p = self.activePeripheral else {
                    completion(.failure(BleError.characteristicNotFound))
                    return
                }
                let opId = UUID()
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    if let index = self.pendingInstallQueue.firstIndex(where: { $0.id == opId }) {
                        let op = self.pendingInstallQueue.remove(at: index)
                        op.completion(.failure(BleError.timeout("installing on Android")))
                    }
                }
                self.pendingInstallQueue.append(PendingOp(id: opId, completion: completion, workItem: workItem))
                p.writeValue(Data([BleProtocol.installOpApk]) + Data(path.utf8), for: char, type: .withResponse)
                DispatchQueue.main.asyncAfter(deadline: .now() + 180, execute: workItem)
            }
        }
    }

    /// Asks the Android how many shared files wait for this Mac (ADR-008).
    func requestShareManifest() {
        guard let char = charControl, let p = activePeripheral, p.state == .connected else { return }
        p.writeValue(Data([BleProtocol.shareOpManifest]), for: char, type: .withResponse)
    }

    /// Android closes its file server. Safe to send when nothing is mounted.
    func stopFsServer() {
        guard let char = charControl, let p = activePeripheral, p.state == .connected else { return }
        p.writeValue(Data([BleProtocol.fsOpStop]), for: char, type: .withResponse)
    }

    /// Tells the Android whether to auto-sync new OEM screenshots via MediaStore observer.
    func writeScreenshotSyncEnabled(_ enabled: Bool) {
        writeImageFeatureFlag(opcode: 0x04, enabled: enabled)
    }

    /// Tells the Android whether to sync images copied to the clipboard.
    func writeClipboardImageSyncEnabled(_ enabled: Bool) {
        writeImageFeatureFlag(opcode: 0x05, enabled: enabled)
    }

    private func writeImageFeatureFlag(opcode: UInt8, enabled: Bool) {
        guard let char = charImage, let p = activePeripheral, p.state == .connected else { return }
        let payload = Data([opcode, enabled ? 0x01 : 0x00])
        p.writeValue(payload, for: char, type: .withResponse)
    }

    // MARK: - Live Clipboard Sync (Android <-> Mac)

    func startLiveSync() {
        guard !isLiveSyncing else { return }
        isLiveSyncing = true
        syncPasteboardWatcher()

        if isGattConnected, let char = charLatest, let p = activePeripheral {
            p.setNotifyValue(true, for: char)
        }
    }

    func stopLiveSync() {
        isLiveSyncing = false
        syncPasteboardWatcher()
        if let char = charLatest, let p = activePeripheral, p.state == .connected {
            // Clip notifications may still want `CB01`.
            p.setNotifyValue(isClipboardNotifySubscribed, for: char)
        }
    }

    func setPasteboardAlertEnabled(_ enabled: Bool) {
        isPasteboardAlertEnabled = enabled
        syncPasteboardWatcher()
    }

    /// Subscribes to `CB01` without starting the two-way clipboard bridge.
    func setClipNotifications(_ enabled: Bool) {
        isClipboardNotifySubscribed = enabled
        guard let char = charLatest, let p = activePeripheral, p.state == .connected else { return }
        p.setNotifyValue(enabled || isLiveSyncing, for: char)
    }

    // MARK: - CB06 Notification Forwarding

    /// Tracks notification-forwarding preference (`wantsLiveLink`) and refreshes
    /// CB06 config on enable. CB06 stays subscribed while connected because 0x0E
    /// (media controls) and 0x0F (stream opened/dismissed) share it.
    func setNotifForwarding(_ enabled: Bool) {
        isNotifForwardSubscribed = enabled
        guard enabled, let char = charNotif, let p = activePeripheral, p.state == .connected else { return }
        p.readValue(for: char)
    }

    func readNotifConfig() {
        guard let char = charNotif, let p = activePeripheral, p.state == .connected else { return }
        p.readValue(for: char)
    }

    func writeNotifCommand(opcode: UInt8, body: [String: Any]? = nil) {
        guard let char = charNotif, let p = activePeripheral, p.state == .connected else { return }
        let payload = CborCodec.encodeCommand(opcode: opcode, body: body)
        p.writeValue(payload, for: char, type: .withResponse)
    }

    /// Negotiated write capacity reported by CoreBluetooth for this link.
    var negotiatedMaxWriteLength: Int {
        activePeripheral?.maximumWriteValueLength(for: .withResponse) ?? 180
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

    @MainActor
    private func fetchTextViaL2cap(path: String) async -> String? {
        guard let psm = await ensureL2capPsm(),
              let data = await fetchViaL2cap(psm: psm, path: path)
        else { return nil }
        return String(decoding: data, as: UTF8.self)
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
    private static func closeL2capChannel(_ channel: CBL2CAPChannel) {
        channel.inputStream.close()
        channel.outputStream.close()
    }

    /// Cached PSM is only valid for the current listen socket; drop it on failure.
    private func dropL2capPsm() {
        phoneL2capPsm = 0
    }

    private func failPendingL2capOpens() {
        let opens = pendingL2capOpens
        pendingL2capOpens.removeAll()
        opens.forEach { $0.continuation.resume(returning: nil) }
    }

    @MainActor
    private func openL2capChannel(psm: UInt16) async -> CBL2CAPChannel? {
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

    private var wantsPasteboardWatcher: Bool {
        isLiveSyncing || isPasteboardAlertEnabled
    }

    private func syncPasteboardWatcher() {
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

    private func checkMacPasteboard() {
        guard wantsPasteboardWatcher else { return }
        let currentCount = NSPasteboard.general.changeCount
        guard currentCount != lastMacChangeCount else { return }
        lastMacChangeCount = currentCount

        if isLiveSyncing, syncClipboardImagesEnabled, let picked = Self.readPasteboardImage() {
            onMacImageDetected?(picked.data, picked.mimeType)
            return
        }

        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else { return }

        if isPasteboardAlertEnabled {
            onMacClipCopied?(text)
        }

        guard isLiveSyncing, text != lastKnownClipText else { return }
        lastKnownClipText = text

        // Android screen off: keep the payload on the Mac until it can be pasted.
        if shouldHoldClipForPhone?() == true {
            onClipHeld?(text)
            return
        }

        writeClip(text) { [weak self] result in
            if case .failure(let err) = result {
                self?.onAutoWriteFailed?(text, err)
            }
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

// MARK: - CBCentralManagerDelegate

extension BleHandshake: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onStateChange?(central.state)
        if central.state == .poweredOn {
            if isProbing {
                beginProbe()
            }
        } else {
            stop()
            stopKeepalive()
            cancelConnectionTimeouts()
            activePeripheral = nil
            clearDiscoveredCharacteristics()
            failAllPendingQueues(with: BleError.bluetoothUnavailable)
            onGattStatusChange?(false)
        }
    }

    // TODO(multi-device): Setup pairs this Mac to a Android over CB04 0x07, but
    // discovery still takes the first ADB0 peripheral. Add a picker keyed by
    // SetupCoordinator.registry before claiming multi-Android links.
    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
        var matchedEndpoint: Endpoint?
        for (uuid, data) in serviceData where uuid == BleProtocol.response || uuid.uuidString.uppercased().contains("ADB0") {
            matchedEndpoint = Endpoint(payload: data)
            if matchedEndpoint != nil { break }
        }
        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let hasResponseUuid = serviceUUIDs.contains(BleProtocol.response)
        guard matchedEndpoint != nil || hasResponseUuid else { return }
        let endpoint = matchedEndpoint ?? Endpoint(ip: "0.0.0.0", port: 0)

        if let old = self.activePeripheral, old.identifier != peripheral.identifier {
            if old.state == .connecting || old.state == .connected {
                central.cancelPeripheralConnection(old)
            }
            self.clearDiscoveredCharacteristics()
        }

        // Retain peripheral for GATT connection
        self.activePeripheral = peripheral
        peripheral.delegate = self

        let devName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name

        if isProbing {
            stop()
            onEndpoint?(endpoint, RSSI.intValue, devName)
        }

        // If any GATT requests are waiting, live sync or clip alerts,
        // notif forwarding, or auto GATT connect need us, connect!
        if !connectCompletionQueue.isEmpty || isLiveSyncing || isClipboardNotifySubscribed || isNotifForwardSubscribed || autoGattConnect {
            if peripheral.state == .connected {
                beginDiscovery(peripheral)
            } else if peripheral.state != .connecting {
                connectPeripheral(peripheral)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        PersistentLogStore.shared.log("ble connected · \(peripheral.name ?? "unknown")")
        stop()
        // Report the link as up only once the clipboard characteristics exist;
        // `didConnect` fires before service discovery, so announcing here would
        // let readers race the characteristic lookup.
        beginDiscovery(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        PersistentLogStore.shared.log("ble connect failed · \(error?.localizedDescription ?? "no error")")
        recoverStalePairing(if: error, peripheral: peripheral)
        stopKeepalive()
        cancelConnectionTimeouts()
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
        }
        clearDiscoveredCharacteristics()
        onGattStatusChange?(false)
        failAllPendingQueues(with: error ?? BleError.disconnected)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // Keep the reason: a silent drop is otherwise impossible to diagnose.
        PersistentLogStore.shared.log("ble disconnected · \(error?.localizedDescription ?? "no error")")
        recoverStalePairing(if: error, peripheral: peripheral)
        stopKeepalive()
        cancelConnectionTimeouts()
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
        }
        clearDiscoveredCharacteristics()
        failPendingL2capOpens()
        onGattStatusChange?(false)

        failAllPendingQueues(with: error ?? BleError.disconnected)

        // The owner (AppModel) owns the reconnect policy: 1s→60s back-off, then
        // standby with a slow probe while the Android is away.
        if isLiveSyncing || isClipboardNotifySubscribed || isNotifForwardSubscribed || autoGattConnect {
            onLinkLost?()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BleHandshake: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard peripheral.identifier == activePeripheral?.identifier,
              peripheral.state == .connected,
              invalidatedServices.contains(where: { $0.uuid == BleProtocol.clipboardService })
        else { return }
        // Android's Bluetooth stack emits Service Changed [0x0001;0xffff] when
        // another GATT service changes, which wipes CoreBluetooth's cached
        // characteristics. Rediscover on the live link instead of timing out.
        PersistentLogStore.shared.log("ble services modified · rediscovering")
        stopKeepalive()
        clearDiscoveredCharacteristics()
        beginDiscovery(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        PersistentLogStore.shared.log(
            "ble services · \(peripheral.services?.count ?? 0) · \(error?.localizedDescription ?? "ok")"
        )
        guard let services = peripheral.services, error == nil else {
            invalidateDeadLink(reason: "discover services error")
            failAllPendingQueues(with: error ?? BleError.serviceNotFound)
            return
        }

        for service in services where service.uuid == BleProtocol.clipboardService {
            peripheral.discoverCharacteristics([
                BleProtocol.charClipLatest,
                BleProtocol.charClipHistory,
                BleProtocol.charClipWrite,
                BleProtocol.charAdbControl,
                BleProtocol.charClipImage,
                BleProtocol.charNotifForward,
                BleProtocol.charTelemetry,
            ], for: service)
            return
        }

        invalidateDeadLink(reason: "clipboard service not found")
        failAllPendingQueues(with: BleError.serviceNotFound)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        PersistentLogStore.shared.log(
            "ble chars · \(service.characteristics?.count ?? 0) · \(error?.localizedDescription ?? "ok")"
        )
        guard let chars = service.characteristics, error == nil else {
            invalidateDeadLink(reason: "discover characteristics error")
            failAllPendingQueues(with: error ?? BleError.characteristicNotFound)
            return
        }

        for char in chars {
            if char.uuid == BleProtocol.charClipLatest {
                charLatest = char
            } else if char.uuid == BleProtocol.charClipHistory {
                charHistory = char
            } else if char.uuid == BleProtocol.charClipWrite {
                charWrite = char
            } else if char.uuid == BleProtocol.charAdbControl {
                charControl = char
            } else if char.uuid == BleProtocol.charClipImage {
                charImage = char
            } else if char.uuid == BleProtocol.charNotifForward {
                charNotif = char
            } else if char.uuid == BleProtocol.charTelemetry {
                charTelemetry = char
            }
        }

        guard charLatest != nil, charWrite != nil else {
            invalidateDeadLink(reason: "required clipboard characteristics missing")
            failAllPendingQueues(with: BleError.characteristicNotFound)
            return
        }

        cancelConnectionTimeouts()
        // Prove possession of the pair token before any GATT reads, subscribes, or writes.
        writePairToken()

        if let char = charLatest, isLiveSyncing || isClipboardNotifySubscribed {
            peripheral.setNotifyValue(true, for: char)
        }
        if let char = charControl {
            peripheral.setNotifyValue(true, for: char)
            peripheral.readValue(for: char)
        }
        if let char = charImage {
            peripheral.setNotifyValue(true, for: char)
        }
        if let char = charNotif {
            peripheral.setNotifyValue(true, for: char)
            peripheral.readValue(for: char)
        }
        if let char = charTelemetry {
            peripheral.setNotifyValue(true, for: char)
            peripheral.readValue(for: char)
        }
        if !didSendMacName, charNotif != nil {
            didSendMacName = true
            // Tell the Android which computer is on the other end so its tile and
            // ongoing card can show the real device name instead of a fallback.
            let macName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            writeNotifCommand(opcode: BleProtocol.notifOpMacName, body: ["name": macName])
        }
        startKeepalive()
        // Queued after the pair-token write on the same characteristic, so the
        // Android is authorized by the time this lands.
        requestShareManifest()
        PersistentLogStore.shared.log("ble ready · notif=\(charNotif != nil) control=\(charControl != nil)")
        onGattStatusChange?(true)
        let callbacks = connectCompletionQueue
        connectCompletionQueue.removeAll()
        callbacks.forEach { $0(.success(())) }
    }

    private func completeLatestClip(_ text: String, ops: [PendingOp<String>]) {
        lastKnownClipText = text
        ops.forEach { $0.completion(.success(text)) }
        onPhoneClipReceived?(text)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == BleProtocol.charClipLatest {
            let ops = pendingReadLatestQueue
            pendingReadLatestQueue.removeAll()
            ops.forEach { $0.workItem.cancel() }

            if let error = error {
                ops.forEach { $0.completion(.failure(error)) }
                return
            }

            let data = characteristic.value ?? Data()
            if data == Self.clipOverflowMarker {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard let text = await self.fetchTextViaL2cap(path: "/clip/latest") else {
                        ops.forEach { $0.completion(.failure(BleError.timeout("reading large clipboard"))) }
                        return
                    }
                    self.completeLatestClip(text, ops: ops)
                }
                return
            }

            let text = String(decoding: data, as: UTF8.self)
            completeLatestClip(text, ops: ops)
        } else if characteristic.uuid == BleProtocol.charClipHistory {
            let ops = pendingReadHistoryQueue
            pendingReadHistoryQueue.removeAll()
            ops.forEach { $0.workItem.cancel() }

            if let error = error {
                ops.forEach { $0.completion(.failure(error)) }
                return
            }

            let raw = characteristic.value.map { String(decoding: $0, as: UTF8.self) } ?? ""
            ops.forEach { $0.completion(.success(Self.parseHistoryLines(raw))) }
        } else if characteristic.uuid == BleProtocol.charAdbControl {
            if let error = error {
                let ops = pendingAdbPortQueue
                pendingAdbPortQueue.removeAll()
                ops.forEach {
                    $0.workItem.cancel()
                    $0.completion(.failure(error))
                }
                return
            }

            // Share count reply/push reuses CB04: [0x0A][count].
            if let data = characteristic.value, data.count >= 2, data[0] == BleProtocol.shareOpManifest {
                onShareManifest?(Int(data[1]))
                return
            }

            // Install result reply reuses CB04: [0x0B][0x00] or [0x0B][0x01][error UTF-8].
            if let data = characteristic.value, data.count >= 2, data[0] == BleProtocol.installOpApk {
                let message = data.count > 2 ? String(decoding: data[2...], as: UTF8.self) : ""
                let result: Result<Bool, Error> = data[1] == 0
                    ? .success(true)
                    : .failure(BleError.adbFailed(message.isEmpty ? "Android install failed" : message))
                if !pendingInstallQueue.isEmpty {
                    let op = pendingInstallQueue.removeFirst()
                    op.workItem.cancel()
                    op.completion(result)
                }
                return
            }

            // Storage endpoint reply reuses CB04: [0x08][port 2B BE][IPv4 4B][token].
            if let data = characteristic.value, data.count >= 7, data[0] == BleProtocol.fsOpStart {
                let port = Int(data[1]) << 8 | Int(data[2])
                let ip = "\(data[3]).\(data[4]).\(data[5]).\(data[6])"
                let token = data.count > 7 ? String(decoding: data[7...], as: UTF8.self) : ""
                let ops = pendingFsQueue
                pendingFsQueue.removeAll()
                ops.forEach {
                    $0.workItem.cancel()
                    $0.completion(.success((ip: ip, port: port, token: token)))
                }
                return
            }

            guard let data = characteristic.value,
                  let state = AdbState(controlPayload: data)
            else {
                let ops = pendingAdbPortQueue
                pendingAdbPortQueue.removeAll()
                ops.forEach {
                    $0.workItem.cancel()
                    $0.completion(.failure(BleError.adbFailed("Invalid ADB payload from Android")))
                }
                return
            }

            onAdbState?(state, AdbState.wifiIp(controlPayload: data))

            switch state {
            case .active(let ep):
                let ops = pendingAdbPortQueue
                pendingAdbPortQueue.removeAll()
                ops.forEach {
                    $0.workItem.cancel()
                    $0.completion(.success((ip: ep.ip, port: ep.port)))
                }
            case .ready:
                // Intermediate capability update while 0x01 activation may still be in flight.
                break
            default:
                let ops = pendingAdbPortQueue
                pendingAdbPortQueue.removeAll()
                ops.forEach {
                    $0.workItem.cancel()
                    $0.completion(.failure(BleError.adbFailed(state.failureMessage)))
                }
            }
        } else if characteristic.uuid == BleProtocol.charTelemetry {
            guard error == nil,
                  let data = characteristic.value,
                  let telemetry = DeviceTelemetry(cborData: data)
            else { return }
            onTelemetryReceived?(telemetry)
        } else if characteristic.uuid == BleProtocol.charClipImage {
            guard let data = characteristic.value, !data.isEmpty else { return }
            let bytes = [UInt8](data)
            let action = bytes[0]
            if action == 0x01 && bytes.count >= 41 { // Image Available
                let port = Int(bytes[1]) << 8 | Int(bytes[2])
                let size = Int(bytes[3]) << 24 | Int(bytes[4]) << 16 | Int(bytes[5]) << 8 | Int(bytes[6])
                let shaHex = bytes[7..<39].map { String(format: "%02x", $0) }.joined()
                let psm = Int(bytes[39]) << 8 | Int(bytes[40])
                phoneL2capPsm = psm
                onPhoneImageAvailable?(port, size, shaHex, psm)
            } else if action == 0x03 && bytes.count >= 5 + PhoneHttp.tokenLength { // Server Ready
                let port = Int(bytes[1]) << 8 | Int(bytes[2])
                let psm = Int(bytes[3]) << 8 | Int(bytes[4])
                phoneL2capPsm = psm
                if let token = String(bytes: bytes[5..<(5 + PhoneHttp.tokenLength)], encoding: .utf8) {
                    PhoneHttp.setToken(token)
                }
                let ops = pendingImagePortQueue
                pendingImagePortQueue.removeAll()
                ops.forEach {
                    $0.workItem.cancel()
                    $0.completion(.success((port: port, psm: psm)))
                }
                onImagePushPortReady?(port, psm)
            }
        } else if characteristic.uuid == BleProtocol.charNotifForward {
            guard let data = characteristic.value, !data.isEmpty else { return }
            handleNotifPacket(data)
        }
    }

    private func handleNotifPacket(_ data: Data) {
        let bytes = [UInt8](data)
        // Chunked frame envelope: [0x80][seq:1B][idx:1B][total:1B][chunkBytes...]
        if bytes[0] == 0x80, bytes.count >= 4 {
            let seq = bytes[1]
            let idx = Int(bytes[2])
            let total = Int(bytes[3])
            guard total > 0, idx < total else { return }
            var entry = notifChunkBuffers[seq] ?? (total: total, chunks: [:])
            entry.chunks[idx] = Data(bytes.dropFirst(4))
            if entry.chunks.count == total {
                notifChunkBuffers.removeValue(forKey: seq)
                var reassembled = Data()
                for i in 0..<total {
                    guard let part = entry.chunks[i] else { return }
                    reassembled.append(part)
                }
                decodeAndDispatchNotifFrame(reassembled)
            } else {
                notifChunkBuffers[seq] = entry
            }
            return
        }

        // Direct read of CB06 returns raw CBOR map (top-5 apps + status) without frame header
        // Note: CBOR map major type 5 starts with 0xA0..0xBF. Frame opcodes are 0x01..0x20.
        if bytes[0] >= 0xA0 && bytes[0] <= 0xBF {
            if let dict = (try? CborCodec.decode(data)) as? [String: Any] {
                if let psm = (dict["psm"] as? Int64).map(Int.init) { phoneL2capPsm = psm }
                onNotifConfigReceived?(dict)
            }
            return
        }

        decodeAndDispatchNotifFrame(data)
    }

    private func decodeAndDispatchNotifFrame(_ frame: Data) {
        guard let (msgType, decoded) = try? CborCodec.decodeFrame(frame) else { return }
        switch msgType {
        case 0x01:
            if let dict = decoded as? [String: Any] { onPhoneNotifReceived?(dict) }
        case 0x06:
            if let arr = decoded as? [[String: Any]] { onPhoneNotifBatchReceived?(arr) }
        case 0x07:
            if let dict = decoded as? [String: Any] { onPhoneNotifDelta?(dict) }
        case 0x08:
            if let dict = decoded as? [String: Any], let nk = dict["nk"] as? String {
                onPhoneNotifRemoved?(nk)
            }
        case 0x09:
            if let dict = decoded as? [String: Any] { onPhoneCallState?(dict) }
        case 0x0A:
            if let dict = decoded as? [String: Any] { onPhoneMediaState?(dict) }
        case BleProtocol.macMediaCmdFrame:
            if let dict = decoded as? [String: Any], let cmd = dict["cmd"] as? String {
                onMacMediaCommand?(cmd)
            }
        case BleProtocol.streamOpenedFrame:
            let dismissed = (decoded as? [String: Any])?["dismissed"] as? Bool ?? false
            onStreamOpened?(dismissed)
        case 0x0B:
            if let dict = decoded as? [String: Any], let on = dict["on"] as? Bool {
                onPhoneScreenState?(on)
            }
        case 0x0C:
            if let dict = decoded as? [String: Any] {
                let pct = (dict["pct"] as? Int64).map(Int.init) ?? 0
                let charging = (dict["charging"] as? Bool) ?? false
                onPhoneBatteryAlert?(pct, charging)
            }
        case 0x20:
            if let dict = decoded as? [String: Any] {
                if let psm = (dict["psm"] as? Int64).map(Int.init) { phoneL2capPsm = psm }
                onNotifConfigReceived?(dict)
            }
        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        let requested = channel.map { $0.psm }
        let index = pendingL2capOpens.firstIndex { open in
            requested.map { $0 == open.psm } ?? false
        } ?? pendingL2capOpens.indices.first
        guard let index else {
            // No waiter (cancelled open): close the late channel instead of leaking it.
            if let channel { Self.closeL2capChannel(channel) }
            return
        }
        let open = pendingL2capOpens.remove(at: index)
        open.continuation.resume(returning: error == nil ? channel : nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        // Any successful GATT write proves the link is alive.
        if error == nil {
            noteKeepaliveSuccess()
        }
        if characteristic.uuid == BleProtocol.charAdbControl {
            if let error {
                pairWriteInFlight = false
                PersistentLogStore.shared.log("control write error: \(error.localizedDescription)")
                noteKeepaliveFailure()
                if Self.isInsufficientAuthError(error) {
                    retryPairToken()
                }
                let fsOps = pendingFsQueue
                pendingFsQueue.removeAll()
                fsOps.forEach {
                    $0.workItem.cancel()
                    $0.completion(.failure(error))
                }
                let installOps = pendingInstallQueue
                pendingInstallQueue.removeAll()
                installOps.forEach {
                    $0.workItem.cancel()
                    $0.completion(.failure(error))
                }
                let adbOps = pendingAdbPortQueue
                pendingAdbPortQueue.removeAll()
                adbOps.forEach {
                    $0.workItem.cancel()
                    $0.completion(.failure(error))
                }
            } else if pairWriteInFlight {
                pairWriteInFlight = false
                reassertSubscriptionsAfterPair(peripheral)
            }
            return
        }
        guard characteristic.uuid == BleProtocol.charClipWrite else {
            if let error = error {
                PersistentLogStore.shared.log("write error (\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
            }
            return
        }
        let ops = pendingWriteQueue
        pendingWriteQueue.removeAll()
        ops.forEach { $0.workItem.cancel() }

        if let error = error {
            invalidateDeadLink(reason: "write error: \(error.localizedDescription)")
            ops.forEach { $0.completion(.failure(BleError.writeFailed(error.localizedDescription))) }
        } else {
            ops.forEach { $0.completion(.success(())) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            // A subscribe that lands before the pair proof is rejected
            // phone-side and the device never joins the notify set, so
            // replies on this characteristic vanish silently. Re-prove
            // the token, then re-subscribe: the pair write queues ahead
            // of the CCCD write on the ATT bearer.
            if Self.isInsufficientAuthError(error) {
                PersistentLogStore.shared.log("subscribe auth rejected (\(characteristic.uuid.uuidString)) · re-pairing")
                retryPairToken()
                peripheral.setNotifyValue(true, for: characteristic)
            } else {
                PersistentLogStore.shared.log("subscribe error (\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
            }
            return
        }
        guard characteristic.uuid == BleProtocol.charNotifForward,
              characteristic.isNotifying
        else { return }
        writeNotifCommand(opcode: 0x16)
    }
}
