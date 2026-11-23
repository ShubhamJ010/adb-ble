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
    private var charNotify: CBCharacteristic?

    // MARK: - State

    private var isProbing = false
    private var probeTimeoutWork: DispatchWorkItem?
    private var pendingTimeout: TimeInterval = BleProtocol.defaultTimeout

    /// A quiet probe: failures are reported only through the completion handler,
    /// never as a user-facing timeout.
    private var isLinkProbe = false

    private(set) var isLiveSyncing = false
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
        pendingTimeout = timeout

        guard central?.state == .poweredOn, peripheralManager?.state == .poweredOn else {
            return
        }
        beginProbe()
    }

    func stop() {
        isProbing = false
        probeTimeoutWork?.cancel()
        probeTimeoutWork = nil
        central?.stopScan()
        peripheralManager?.stopAdvertising()
    }

    private func beginProbe() {
        guard isProbing, let central, let peripheralManager else { return }

        peripheralManager.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [BleProtocol.probe],
            CBAdvertisementDataLocalNameKey: BleProtocol.probeName,
        ])
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isProbing else { return }
            self.stop()
            self.failAllPendingQueues(with: BleError.phoneNotFound)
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
    }

    /// Tear down any dead, stale, or timed-out GATT connection cleanly so future
    /// operations discover and bind the active peripheral without hanging.
    func invalidateDeadLink(reason: String? = nil) {
        if let p = activePeripheral {
            central?.cancelPeripheralConnection(p)
        }
        activePeripheral = nil
        charLatest = nil
        charHistory = nil
        charWrite = nil
        charNotify = nil
        onGattStatusChange?(false)
        if isLiveSyncing || isClipboardNotifySubscribed || autoGattConnect {
            onLinkLost?()
        }
    }

    // MARK: - GATT Connection Management

    func ensureGattConnected(timeout: TimeInterval = 8.0, completion: @escaping (Result<Void, Error>) -> Void) {
        prepare()

        guard let central, central.state == .poweredOn else {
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
        let connected = central.retrieveConnectedPeripherals(withServices: [BleProtocol.clipboardService])
        if let p = connected.first, p.state == .connected {
            bindAndConnectPeripheral(p)
            return
        }

        if let p = activePeripheral, p.state == .connected {
            bindAndConnectPeripheral(p)
            return
        }

        // 2. Broadcast probe to wake phone and trigger connectable response beacon
        start(timeout: timeout)

        // Arm overall connection timeout fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout + 0.5) { [weak self] in
            guard let self else { return }
            if !self.isGattConnected && !self.connectCompletionQueue.isEmpty {
                self.failAllPendingQueues(with: BleError.phoneNotFound)
                self.invalidateDeadLink(reason: "GATT connection timeout")
            }
        }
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
            p.discoverServices([BleProtocol.clipboardService])
        } else {
            central?.connect(p, options: nil)
        }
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

    /// Asks the Android app to post a handover notification (`CB04`). Links are
    /// tappable on the phone; plain text is shown as the body.
    func postHandoverNotification(_ text: String, isLink: Bool, completion: @escaping (Result<Void, Error>) -> Void) {
        let flattened = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !flattened.isEmpty else {
            completion(.success(()))
            return
        }
        let bounded = flattened.count > 500 ? String(flattened.prefix(500)) + "…" : flattened

        ensureGattConnected { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                completion(.failure(err))
            case .success:
                guard let char = self.charNotify, let p = self.activePeripheral else {
                    completion(.failure(BleError.characteristicNotFound))
                    return
                }
                let payload = (isLink ? "link\n" : "text\n") + bounded
                guard let data = payload.data(using: .utf8) else {
                    completion(.failure(BleError.writeFailed("Encoding error")))
                    return
                }

                let opId = UUID()
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    if let index = self.pendingWriteQueue.firstIndex(where: { $0.id == opId }) {
                        let op = self.pendingWriteQueue.remove(at: index)
                        self.invalidateDeadLink(reason: "timeout posting handover notification")
                        op.completion(.failure(BleError.timeout("posting handover notification")))
                    }
                }
                let op = PendingOp(id: opId, completion: completion, workItem: workItem)
                self.pendingWriteQueue.append(op)
                p.writeValue(data, for: char, type: .withResponse)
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

    private func stopPasteboardWatcher() {
        liveSyncTimer?.invalidate()
        liveSyncTimer = nil
    }

    private func checkMacPasteboard() {
        guard isLiveSyncing else { return }
        let currentCount = NSPasteboard.general.changeCount
        guard currentCount != lastMacChangeCount else { return }
        lastMacChangeCount = currentCount

        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty,
              text != lastKnownClipText
        else { return }

        lastKnownClipText = text
        writeClip(text) { _ in }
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
            activePeripheral = nil
            charLatest = nil
            charHistory = nil
            charWrite = nil
            charNotify = nil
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
                    self.charNotify = nil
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
                        peripheral.discoverServices([BleProtocol.clipboardService])
                    } else if peripheral.state != .connecting {
                        central.connect(peripheral, options: nil)
                    }
                }
                return
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        stop()
        onGattStatusChange?(true)
        peripheral.discoverServices([BleProtocol.clipboardService])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
        }
        charLatest = nil
        charHistory = nil
        charWrite = nil
        charNotify = nil
        onGattStatusChange?(false)
        failAllPendingQueues(with: error ?? BleError.disconnected)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
        }
        charLatest = nil
        charHistory = nil
        charWrite = nil
        charNotify = nil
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
                BleProtocol.charClipNotify,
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
            } else if char.uuid == BleProtocol.charClipNotify {
                charNotify = char
            }
        }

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
