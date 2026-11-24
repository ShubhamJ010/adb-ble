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
    var onClipPushed: ((String) -> Void)?
    var onGattStatusChange: ((Bool) -> Void)?
    /// Fired when the GATT link drops while live sync is active. The owner decides
    /// whether to retry now, back off, or sleep.
    var onLinkLost: (() -> Void)?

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
    /// Gates whether Mac pasteboard image changes are read & pushed.
    var syncClipboardImagesEnabled = true
    /// `CB01` is watched for alerts even when the two-way bridge is off.
    private(set) var isClipboardNotifySubscribed = false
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
    private var pendingAdbPortQueue: [PendingOp<Int>] = []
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
        charLatest = nil
        charHistory = nil
        charWrite = nil
        charControl = nil
        onGattStatusChange?(false)
        if isLiveSyncing || isClipboardNotifySubscribed || autoGattConnect {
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

    // MARK: - On-Demand ADB Enhancement

    func requestAdbPort(completion: @escaping (Result<Int, Error>) -> Void) {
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
        startPasteboardWatcher()

        ensureGattConnected { [weak self] result in
            guard let self, self.isLiveSyncing else { return }
            if case .success = result, let char = self.charLatest, let p = self.activePeripheral {
                p.setNotifyValue(true, for: char)
            }
        }
    }

    func stopLiveSync() {
        isLiveSyncing = false
        stopPasteboardWatcher()
        if let char = charLatest, let p = activePeripheral, p.state == .connected {
            // Clip notifications may still want `CB01`.
            p.setNotifyValue(isClipboardNotifySubscribed, for: char)
        }
    }

    /// Subscribes to `CB01` without starting the two-way clipboard bridge.
    func setClipNotifications(_ enabled: Bool) {
        isClipboardNotifySubscribed = enabled
        guard let char = charLatest, let p = activePeripheral, p.state == .connected else { return }
        p.setNotifyValue(enabled || isLiveSyncing, for: char)
    }

    private func startPasteboardWatcher() {
        lastMacChangeCount = NSPasteboard.general.changeCount
        liveSyncTimer?.invalidate()
        liveSyncTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            self?.checkMacPasteboard()
        }
    }

    /// Syncs the watcher's changeCount after AppModel writes a phone-synced clip/image
    /// into NSPasteboard so the incoming payload is never bounced back as a Mac copy.
    func markLocalPasteboardChange() {
        lastMacChangeCount = NSPasteboard.general.changeCount
    }

    private func stopPasteboardWatcher() {
        liveSyncTimer?.invalidate()
        liveSyncTimer = nil
    }

    private func checkMacPasteboard() {
        guard isLiveSyncing else { return }
        let currentCount = NSPasteboard.general.changeCount
        guard currentCount != lastMacChangeCount else { return }
        lastMacChangeCount = currentCount

        if syncClipboardImagesEnabled, let picked = Self.readPasteboardImage() {
            onMacImageDetected?(picked.data, picked.mimeType)
            return
        }

        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty,
              text != lastKnownClipText
        else { return }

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
            charLatest = nil
            charHistory = nil
            charWrite = nil
            charControl = nil
            charImage = nil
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
                    self.charLatest = nil
                    self.charHistory = nil
                    self.charWrite = nil
                    self.charControl = nil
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
                // or auto GATT connect need us, connect!
                if !connectCompletionQueue.isEmpty || isLiveSyncing || isClipboardNotifySubscribed || autoGattConnect {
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
        charLatest = nil
        charHistory = nil
        charWrite = nil
        charControl = nil
        charImage = nil
        onGattStatusChange?(false)
        failAllPendingQueues(with: error ?? BleError.disconnected)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        cancelConnectionTimeouts()
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
        }
        charLatest = nil
        charHistory = nil
        charWrite = nil
        charControl = nil
        charImage = nil
        onGattStatusChange?(false)

        failAllPendingQueues(with: error ?? BleError.disconnected)

        // The owner (AppModel) owns the reconnect policy: instant retry while at
        // the desk, back-off 5s → 30s → sleep when the phone walks away.
        if isLiveSyncing || isClipboardNotifySubscribed || autoGattConnect {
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
            } else if char.uuid == BleProtocol.charClipImage {
                charImage = char
                peripheral.setNotifyValue(true, for: char)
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
            let lines = raw.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0 != "[Empty]" }

            ops.forEach { $0.completion(.success(lines)) }
        } else if characteristic.uuid == BleProtocol.charAdbControl {
            let ops = pendingAdbPortQueue
            pendingAdbPortQueue.removeAll()
            ops.forEach { $0.workItem.cancel() }

            if let error = error {
                ops.forEach { $0.completion(.failure(error)) }
                return
            }

            guard let data = characteristic.value, data.count >= 3 else {
                ops.forEach { $0.completion(.failure(BleError.writeFailed("Invalid ADB payload from phone"))) }
                return
            }

            let bytes = [UInt8](data)
            let status = bytes[0]
            let port = Int(bytes[1]) << 8 | Int(bytes[2])

            if status == 0x01 && port > 0 {
                ops.forEach { $0.completion(.success(port)) }
            } else if status == 0x02 {
                ops.forEach { $0.completion(.failure(BleError.writeFailed("Shizuku is not running on phone"))) }
            } else {
                ops.forEach { $0.completion(.failure(BleError.writeFailed("Failed to activate ADB on phone"))) }
            }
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
                let ops = pendingImagePortQueue
                pendingImagePortQueue.removeAll()
                ops.forEach {
                    $0.workItem.cancel()
                    $0.completion(.success(port))
                }
                onImagePushPortReady?(port)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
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
        // Notification state updated
    }
}
