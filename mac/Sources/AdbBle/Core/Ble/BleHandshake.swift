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
            return "Phone not found — ensure Bluetooth & AdbBle service active on phone"
        case .timeout(let op):
            return "Timeout during \(op)"
        case .disconnected:
            return "Disconnected from phone GATT server"
        case .serviceNotFound:
            return "Clipboard GATT service (CB00) not found on phone"
        case .characteristicNotFound:
            return "Required clipboard characteristic not found"
        case .writeFailed(let msg):
            return "Failed writing clipboard to phone: \(msg)"
        case .adbFailed(let msg):
            return msg
        }
    }
}

/// Manages all BLE operations:
/// 1. Broadcasts Mac `ADB2` probe and scans for Phone `ADB0` response beacon (ADB IP:port).
/// 2. Connects to Phone GATT Server for Clipboard service `CB00`.
/// 3. Reads latest clipboard (`CB01`), history dump (`CB02`), and writes clips (`CB03`).
/// 4. Subscribes to live clipboard notifications from phone (`CB01` notify).
final class BleHandshake: NSObject {
    // MARK: - Callbacks (always dispatched on main queue)

    var onEndpoint: ((Endpoint, Int, String?) -> Void)?
    var onTimeout: (() -> Void)?
    var onStateChange: ((CBManagerState) -> Void)?
    var onPhoneClipReceived: ((String) -> Void)?
    var onPhoneImageAvailable: ((_ port: Int, _ size: Int, _ sha256: String) -> Void)?
    var onImagePushPortReady: ((_ port: Int) -> Void)?
    var onMacImageDetected: ((_ data: Data, _ mimeType: String) -> Void)?
    var onMacClipCopied: ((String) -> Void)?
    var onClipPushed: ((String) -> Void)?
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
    var onPhoneScreenState: ((Bool) -> Void)?
    var onPhoneBatteryAlert: ((Int, Bool) -> Void)?
    var onTelemetryReceived: ((DeviceTelemetry) -> Void)?
    var onAdbState: ((AdbState) -> Void)?

    // MARK: - CoreBluetooth Objects

    private var central: CBCentralManager?
    private var peripheralManager: CBPeripheralManager?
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
    /// Lazy subscription to `CB06` notification forwarding.
    private(set) var isNotifForwardSubscribed = false
    /// Chunk reassembly buffer for CB06 frames larger than ATT MTU.
    private var notifChunkBuffers: [UInt8: (total: Int, chunks: [Int: Data])] = [:]
    /// Pending L2CAP CoC open continuation for BLE-only asset fetch.
    private var pendingL2capContinuations: [CheckedContinuation<CBL2CAPChannel?, Never>] = []
    /// Automatically connects to phone GATT server when discovered
    var autoGattConnect = false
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
    private var pendingImagePortQueue: [PendingOp<Int>] = []

    /// Deadline for the GATT connect phase (beacon seen → `didConnect`).
    private var connectTimeoutWork: DispatchWorkItem?
    /// Deadline for service/characteristic discovery (`didConnect` → characteristics).
    private var discoveryTimeoutWork: DispatchWorkItem?

    var isGattConnected: Bool {
        activePeripheral?.state == .connected && charLatest != nil && charWrite != nil
    }

    // MARK: - Lifecycle

    func prepare() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }
        if peripheralManager == nil {
            peripheralManager = CBPeripheralManager(delegate: self, queue: .main)
        }
    }

    // MARK: - ADB Probe Handshake

    func start(timeout: TimeInterval) {
        prepare()
        guard !isProbing else { return }
        isProbing = true
        probeStarted = false
        pendingTimeout = timeout

        guard let central, let peripheralManager else {
            isProbing = false
            failAllPendingQueues(with: BleError.bluetoothUnavailable)
            return
        }
        // Radios come up asynchronously after `prepare()` (state `.unknown`
        // first). A probe needs both the central and the advertiser, so hold it
        // pending until the state delegates report both as powered on instead
        // of failing it and forcing a back-off retry.
        switch (central.state, peripheralManager.state) {
        case (.poweredOn, .poweredOn):
            beginProbe()
        case (.poweredOff, _), (_, .poweredOff),
             (.unauthorized, _), (_, .unauthorized),
             (.unsupported, _), (_, .unsupported):
            isProbing = false
            failAllPendingQueues(with: BleError.bluetoothUnavailable)
        default:
            // Hold the probe until both radios report powered on; the state
            // delegates call `beginProbe()`. Keep a deadline so a radio that
            // never comes up fails the callers instead of hanging them.
            armProbeTimeout(with: BleError.bluetoothUnavailable)
        }
    }

    func stop() {
        isProbing = false
        probeStarted = false
        probeTimeoutWork?.cancel()
        probeTimeoutWork = nil
        central?.stopScan()
        peripheralManager?.stopAdvertising()
    }

    private func beginProbe() {
        guard isProbing, !probeStarted, let central, let peripheralManager,
              central.state == .poweredOn, peripheralManager.state == .poweredOn
        else { return }
        probeStarted = true

        peripheralManager.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [BleProtocol.probe],
            CBAdvertisementDataLocalNameKey: BleProtocol.probeName,
        ])
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )

        armProbeTimeout(with: BleError.phoneNotFound)
    }

    /// Arms the single probe deadline. It covers both the wait for the radios
    /// and the search for the phone's beacon.
    private func armProbeTimeout(with error: Error) {
        probeTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isProbing else { return }
            self.stop()
            self.failAllPendingQueues(with: error)
            if !self.isLinkProbe {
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
    }

    private func clearDiscoveredCharacteristics() {
        charLatest = nil
        charHistory = nil
        charWrite = nil
        charControl = nil
        charImage = nil
        charNotif = nil
        charTelemetry = nil
        notifChunkBuffers.removeAll()
    }

    /// Tear down any dead, stale, or timed-out GATT connection cleanly so future
    /// operations discover and bind the active peripheral without hanging.
    func invalidateDeadLink(reason: String? = nil) {
        if let reason {
            PersistentLogStore.shared.log("ble link reset · \(reason)")
        }
        cancelConnectionTimeouts()
        if let p = activePeripheral {
            central?.cancelPeripheralConnection(p)
        }
        activePeripheral = nil
        clearDiscoveredCharacteristics()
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

        // 2. Broadcast probe to wake phone and trigger connectable response beacon.
        // The probe, connect, and discovery phases each own a deadline (see
        // `armConnectTimeout`/`beginDiscovery`), so a late beacon can't eat the
        // budget a healthy connection needs to finish discovering.
        start(timeout: timeout)
    }

    /// Quiet reconnect used by Smart Always-On: probes for the phone without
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
                guard let char = self.charHistory, let p = self.activePeripheral else {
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
                self.pendingReadHistoryQueue.append(op)
                p.readValue(for: char)
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: workItem)
            }
        }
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

    func requestAdbPort(completion: @escaping (Result<(ip: String?, port: Int), Error>) -> Void) {
        ensureGattConnected { [weak self] result in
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
                        self.invalidateDeadLink(reason: "timeout requesting ADB port")
                        op.completion(.failure(BleError.timeout("requesting ADB port from phone")))
                    }
                }
                let op = PendingOp(id: opId, completion: completion, workItem: workItem)
                self.pendingAdbPortQueue.append(op)
                p.writeValue(Data([0x01]), for: char, type: .withResponse)
                DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: workItem)
            }
        }
    }

    func requestImagePushPort(completion: @escaping (Result<Int, Error>) -> Void) {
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
                        op.completion(.failure(BleError.timeout("requesting image push port from phone")))
                    }
                }
                let op = PendingOp(id: opId, completion: completion, workItem: workItem)
                self.pendingImagePortQueue.append(op)
                p.writeValue(Data([0x02]), for: char, type: .withResponse)
                DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: workItem)
            }
        }
    }

    /// Tells the phone whether to auto-sync new OEM screenshots via MediaStore observer.
    func writeScreenshotSyncEnabled(_ enabled: Bool) {
        writeImageFeatureFlag(opcode: 0x04, enabled: enabled)
    }

    /// Tells the phone whether to sync images copied to the clipboard.
    func writeClipboardImageSyncEnabled(_ enabled: Bool) {
        writeImageFeatureFlag(opcode: 0x05, enabled: enabled)
    }

    private func writeImageFeatureFlag(opcode: UInt8, enabled: Bool) {
        guard let char = charImage, let p = activePeripheral, p.state == .connected else { return }
        let payload = Data([opcode, enabled ? 0x01 : 0x00])
        p.writeValue(payload, for: char, type: .withResponse)
    }

    // MARK: - Live Clipboard Sync (Phone <-> Mac)

    func startLiveSync() {
        guard !isLiveSyncing else { return }
        isLiveSyncing = true
        isLinkProbe = false
        syncPasteboardWatcher()

        ensureGattConnected { [weak self] result in
            guard let self, self.isLiveSyncing else { return }
            if case .success = result, let char = self.charLatest, let p = self.activePeripheral {
                p.setNotifyValue(true, for: char)
            }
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

    /// Lazily subscribes/unsubscribes `CB06` and reads initial top-5 config on enable.
    func setNotifForwarding(_ enabled: Bool) {
        isNotifForwardSubscribed = enabled
        guard let char = charNotif, let p = activePeripheral, p.state == .connected else { return }
        p.setNotifyValue(enabled, for: char)
        if enabled {
            p.readValue(for: char)
        }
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

    /// Fetches `/app/...` asset over BLE L2CAP CoC when Wi-Fi HTTP is unavailable.
    @MainActor
    func fetchViaL2cap(psm: UInt16, path: String) async -> Data? {
        guard psm > 0, let p = activePeripheral, p.state == .connected else { return nil }
        let channel: CBL2CAPChannel? = await withCheckedContinuation { cont in
            self.pendingL2capContinuations.append(cont)
            p.openL2CAPChannel(CBL2CAPPSM(psm))
        }
        guard let channel else { return nil }
        return await Task.detached(priority: .utility) {
            Self.performL2capExchange(channel: channel, path: path)
        }.value
    }

    private static func performL2capExchange(channel: CBL2CAPChannel, path: String) -> Data? {
        guard let out = channel.outputStream, let inp = channel.inputStream else { return nil }
        out.open()
        inp.open()
        defer {
            out.close()
            inp.close()
        }
        let pathData = Data(path.utf8)
        var reqLen = UInt32(pathData.count).bigEndian
        var req = Data(bytes: &reqLen, count: 4)
        req.append(pathData)
        guard writeAll(req, to: out) else { return nil }

        guard let header = readExact(6, from: inp) else { return nil }
        let status = Int(header[0]) << 8 | Int(header[1])
        let bodyLen = Int(UInt32(header[2]) << 24 | UInt32(header[3]) << 16 | UInt32(header[4]) << 8 | UInt32(header[5]))
        guard status == 200, bodyLen > 0, bodyLen <= 2 * 1024 * 1024 else { return nil }
        return readExact(bodyLen, from: inp)
    }

    private static func writeAll(_ data: Data, to stream: OutputStream) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let n = stream.write(base.advanced(by: offset), maxLength: data.count - offset)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    private static func readExact(_ count: Int, from stream: InputStream) -> Data? {
        var out = Data()
        out.reserveCapacity(count)
        var buf = [UInt8](repeating: 0, count: min(count, 4096))
        while out.count < count {
            let need = min(buf.count, count - out.count)
            let n = stream.read(&buf, maxLength: need)
            if n <= 0 { return nil }
            out.append(buf, count: n)
        }
        return out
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

    /// Syncs the watcher's changeCount after AppModel writes a phone-synced clip/image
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
        writeClip(text) { _ in }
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
            cancelConnectionTimeouts()
            activePeripheral = nil
            clearDiscoveredCharacteristics()
            failAllPendingQueues(with: BleError.bluetoothUnavailable)
            onGattStatusChange?(false)
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] else {
            return
        }

        for (uuid, data) in serviceData {
            if uuid == BleProtocol.response || uuid.uuidString.uppercased().contains("ADB0") {
                guard let endpoint = Endpoint(payload: data) else { continue }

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
                return
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        stop()
        // Report the link as up only once the clipboard characteristics exist;
        // `didConnect` fires before service discovery, so announcing here would
        // let readers race the characteristic lookup.
        beginDiscovery(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        cancelConnectionTimeouts()
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
        }
        clearDiscoveredCharacteristics()
        onGattStatusChange?(false)
        failAllPendingQueues(with: error ?? BleError.disconnected)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        cancelConnectionTimeouts()
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
        }
        clearDiscoveredCharacteristics()
        let l2capConts = pendingL2capContinuations
        pendingL2capContinuations.removeAll()
        l2capConts.forEach { $0.resume(returning: nil) }
        onGattStatusChange?(false)

        failAllPendingQueues(with: error ?? BleError.disconnected)

        // The owner (AppModel) owns the reconnect policy: instant retry while at
        // the desk, back-off 5s → 30s → sleep when the phone walks away.
        if isLiveSyncing || isClipboardNotifySubscribed || isNotifForwardSubscribed || autoGattConnect {
            onLinkLost?()
        }
    }
}

// MARK: - CBPeripheralManagerDelegate

extension BleHandshake: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        onStateChange?(peripheral.state)
        if peripheral.state == .poweredOn && isProbing {
            beginProbe()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BleHandshake: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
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
        guard let chars = service.characteristics, error == nil else {
            invalidateDeadLink(reason: "discover characteristics error")
            failAllPendingQueues(with: error ?? BleError.characteristicNotFound)
            return
        }

        for char in chars {
            if char.uuid == BleProtocol.charClipLatest {
                charLatest = char
                if isLiveSyncing || isClipboardNotifySubscribed {
                    peripheral.setNotifyValue(true, for: char)
                }
            } else if char.uuid == BleProtocol.charClipHistory {
                charHistory = char
            } else if char.uuid == BleProtocol.charClipWrite {
                charWrite = char
            } else if char.uuid == BleProtocol.charAdbControl {
                charControl = char
                peripheral.setNotifyValue(true, for: char)
                peripheral.readValue(for: char)
            } else if char.uuid == BleProtocol.charClipImage {
                charImage = char
                peripheral.setNotifyValue(true, for: char)
            } else if char.uuid == BleProtocol.charNotifForward {
                charNotif = char
                if isNotifForwardSubscribed {
                    peripheral.setNotifyValue(true, for: char)
                    peripheral.readValue(for: char)
                }
            } else if char.uuid == BleProtocol.charTelemetry {
                charTelemetry = char
                peripheral.setNotifyValue(true, for: char)
                peripheral.readValue(for: char)
            }
        }

        guard charLatest != nil, charWrite != nil else {
            invalidateDeadLink(reason: "required clipboard characteristics missing")
            failAllPendingQueues(with: BleError.characteristicNotFound)
            return
        }

        cancelConnectionTimeouts()
        onGattStatusChange?(true)
        let callbacks = connectCompletionQueue
        connectCompletionQueue.removeAll()
        callbacks.forEach { $0(.success(())) }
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

            let text = characteristic.value.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            lastKnownClipText = text

            ops.forEach { $0.completion(.success(text)) }
            onPhoneClipReceived?(text)
        } else if characteristic.uuid == BleProtocol.charClipHistory {
            let ops = pendingReadHistoryQueue
            pendingReadHistoryQueue.removeAll()
            ops.forEach { $0.workItem.cancel() }

            if let error = error {
                ops.forEach { $0.completion(.failure(error)) }
                return
            }

            let raw = characteristic.value.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            // Use ASCII Record Separator (\u{1E}) as the primary entry delimiter.
            // Falls back to newline splitting only when no RS is present (old firmware).
            let delimiter: String = raw.contains("\u{1E}") ? "\u{1E}" : "\n"
            let lines = raw.components(separatedBy: delimiter)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0 != "[Empty]" }

            ops.forEach { $0.completion(.success(lines)) }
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

            guard let data = characteristic.value,
                  let state = AdbState(controlPayload: data)
            else {
                let ops = pendingAdbPortQueue
                pendingAdbPortQueue.removeAll()
                ops.forEach {
                    $0.workItem.cancel()
                    $0.completion(.failure(BleError.adbFailed("Invalid ADB payload from phone")))
                }
                return
            }

            onAdbState?(state)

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
            if action == 0x01 && bytes.count >= 7 { // Image Available
                let port = Int(bytes[1]) << 8 | Int(bytes[2])
                let size = Int(bytes[3]) << 24 | Int(bytes[4]) << 16 | Int(bytes[5]) << 8 | Int(bytes[6])
                var shaHex = ""
                if bytes.count >= 39 {
                    let shaSlice = bytes[7..<39]
                    shaHex = shaSlice.map { String(format: "%02x", $0) }.joined()
                }
                onPhoneImageAvailable?(port, size, shaHex)
            } else if action == 0x03 && bytes.count >= 3 { // Server Ready for Push
                let port = Int(bytes[1]) << 8 | Int(bytes[2])
                if bytes.count - 3 == PhoneHttp.tokenLength,
                   let token = String(bytes: bytes[3...], encoding: .utf8) {
                    PhoneHttp.setToken(token)
                }
                let ops = pendingImagePortQueue
                pendingImagePortQueue.removeAll()
                ops.forEach {
                    $0.workItem.cancel()
                    $0.completion(.success(port))
                }
                onImagePushPortReady?(port)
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
            if let dict = decoded as? [String: Any] { onNotifConfigReceived?(dict) }
        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard !pendingL2capContinuations.isEmpty else { return }
        let cont = pendingL2capContinuations.removeFirst()
        cont.resume(returning: error == nil ? channel : nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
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
        guard characteristic.uuid == BleProtocol.charNotifForward,
              error == nil,
              characteristic.isNotifying
        else { return }
        writeNotifCommand(opcode: 0x16)
    }
}
