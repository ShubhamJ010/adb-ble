import CoreBluetooth
import Foundation

/// Runs the BLE handshake: advertise the `ADB2` probe and listen for the
/// phone's `ADB0` beacon. Managers are created once and reused; scanning
/// stops the moment an endpoint arrives or the attempt is cancelled.
final class BleHandshake: NSObject {
    /// Called on the main queue when the phone replies.
    var onEndpoint: ((Endpoint, Int) -> Void)?
    /// Called on the main queue when no reply arrived in time.
    var onTimeout: (() -> Void)?
    /// Called on the main queue whenever Bluetooth availability changes.
    var onStateChange: ((CBManagerState) -> Void)?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheralManager?
    private var timeoutWork: DispatchWorkItem?
    private var pendingTimeout: TimeInterval = BleProtocol.defaultTimeout
    private var isRunning = false

    /// Creates the Bluetooth managers so the app can show the radio state
    /// before the first probe.
    func prepare() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }
        if peripheral == nil {
            peripheral = CBPeripheralManager(delegate: self, queue: .main)
        }
    }

    /// Starts advertising and scanning. A later call while running restarts
    /// the timeout only.
    func start(timeout: TimeInterval) {
        prepare()
        guard !isRunning else { return }
        isRunning = true
        pendingTimeout = timeout

        guard central?.state == .poweredOn, peripheral?.state == .poweredOn else {
            return // begin once both report poweredOn
        }
        begin()
    }

    /// Stops advertising, scanning, and the timeout.
    func stop() {
        isRunning = false
        timeoutWork?.cancel()
        timeoutWork = nil
        central?.stopScan()
        peripheral?.stopAdvertising()
    }

    private func begin() {
        guard isRunning, let central, let peripheral else { return }

        peripheral.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [BleProtocol.probe],
            CBAdvertisementDataLocalNameKey: BleProtocol.probeName,
        ])
        central.scanForPeripherals(
            withServices: [BleProtocol.response],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            self.stop()
            self.onTimeout?()
        }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + pendingTimeout, execute: work)
    }

    private func finish(with endpoint: Endpoint, rssi: Int) {
        stop()
        onEndpoint?(endpoint, rssi)
    }
}

// MARK: - CBCentralManagerDelegate

extension BleHandshake: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onStateChange?(central.state)
        if central.state == .poweredOn {
            beginIfReady()
        } else if isRunning {
            stop()
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard isRunning,
              let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]
        else { return }

        for (uuid, data) in serviceData where uuid == BleProtocol.response {
            guard let endpoint = Endpoint(payload: data) else { continue }
            finish(with: endpoint, rssi: RSSI.intValue)
            return
        }
    }
}

// MARK: - CBPeripheralManagerDelegate

extension BleHandshake: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        onStateChange?(peripheral.state)
        if peripheral.state == .poweredOn {
            beginIfReady()
        } else if isRunning {
            stop()
        }
    }

    private func beginIfReady() {
        guard central?.state == .poweredOn, peripheral?.state == .poweredOn else { return }
        begin()
    }
}
