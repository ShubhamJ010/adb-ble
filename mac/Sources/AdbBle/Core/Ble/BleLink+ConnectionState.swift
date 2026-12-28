import AppKit
import CoreBluetooth
import Foundation

extension BleLink {
    var activePeripheralName: String? {
        let name = activePeripheral?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (name?.isEmpty == false) ? name : nil
    }

    // MARK: - GATT Characteristics

    func setMirrorClipboardPaused(_ paused: Bool) {
        guard paused != isMirrorClipboardPaused else { return }
        isMirrorClipboardPaused = paused
        lastMacChangeCount = NSPasteboard.general.changeCount
        syncPasteboardWatcher()
    }
    /// Gates whether Mac pasteboard image changes are read & pushed.
    struct PendingL2capOpen {
        let id: UUID
        let psm: CBL2CAPPSM
        let continuation: CheckedContinuation<CBL2CAPChannel?, Never>
    }
    struct PendingOp<T> {
        let id: UUID
        let completion: (Result<T, Error>) -> Void
        let workItem: DispatchWorkItem
    }

    /// Parked completions for one request kind. A reply drains the whole queue;
    /// a deadline removes only its own op, so a late reply can't fail a live op.
    final class PendingQueue<T> {
        var ops: [PendingOp<T>] = []

        var isEmpty: Bool { ops.isEmpty }

        func append(_ op: PendingOp<T>) {
            ops.append(op)
        }

        func takeFirst() -> PendingOp<T>? {
            ops.isEmpty ? nil : ops.removeFirst()
        }

        func takeAll() -> [PendingOp<T>] {
            defer { ops.removeAll() }
            return ops
        }

        func removeAndFail(_ id: UUID, _ error: Error) -> Bool {
            guard let index = ops.firstIndex(where: { $0.id == id }) else { return false }
            let op = ops.remove(at: index)
            op.workItem.cancel()
            op.completion(.failure(error))
            return true
        }

        func failAll(_ error: Error) {
            takeAll().forEach {
                $0.workItem.cancel()
                $0.completion(.failure(error))
            }
        }

        func succeedAll(_ value: T) {
            takeAll().forEach {
                $0.workItem.cancel()
                $0.completion(.success(value))
            }
        }
    }

    // Queued callbacks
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

    func beginProbe() {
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
    func armProbeTimeout(with error: Error) {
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

    func failAllPendingQueues(with error: Error) {
        let connectCallbacks = connectCompletionQueue
        connectCompletionQueue.removeAll()
        connectCallbacks.forEach { $0(.failure(error)) }

        pendingReadLatest.failAll(error)
        pendingWrite.failAll(error)
        pendingAdbPort.failAll(error)
        pendingImagePort.failAll(error)
        pendingFs.failAll(error)
        pendingInstall.failAll(error)
    }

    /// Parks a completion until its reply lands or the deadline fires. A link
    /// that misses a reply is half-open, so timeouts that prove liveness drop it.
    func park<T>(
        _ keyPath: WritableKeyPath<BleLink, PendingQueue<T>>,
        completion: @escaping (Result<T, Error>) -> Void,
        deadline: TimeInterval,
        timeout: String,
        invalidatesLink: Bool = false
    ) {
        let opId = UUID()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let expired = self[keyPath: keyPath].removeAndFail(opId, BleError.timeout(timeout))
            if expired, invalidatesLink {
                self.invalidateDeadLink(reason: "timeout \(timeout)")
            }
        }
        self[keyPath: keyPath].append(PendingOp(id: opId, completion: completion, workItem: workItem))
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline, execute: workItem)
    }

    func clearDiscoveredCharacteristics() {
        pairWriteInFlight = false
        charLatest = nil
        charWrite = nil
        charControl = nil
        charImage = nil
        charNotif = nil
        charTelemetry = nil
        didSendMacName = false
        phoneL2capPsm = 0
        notifChunkBuffers.removeAll()
        telemetryChunkBuffers.removeAll()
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
        if central.state == .poweredOn, advertisementFilter == nil {
            let connected = central.retrieveConnectedPeripherals(withServices: [BleProtocol.clipboardService])
            if let p = connected.first, p.state == .connected {
                bindAndConnectPeripheral(p)
                return
            }
        }

        if advertisementFilter == nil, let p = activePeripheral, p.state == .connected {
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

    func bindAndConnectPeripheral(_ p: CBPeripheral) {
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
    func connectPeripheral(_ p: CBPeripheral) {
        armConnectTimeout()
        central?.connect(p, options: nil)
    }

    func armConnectTimeout() {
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
}
