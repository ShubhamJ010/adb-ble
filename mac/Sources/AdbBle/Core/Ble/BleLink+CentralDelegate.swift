import AppKit
import CoreBluetooth
import Foundation

extension BleLink: CBCentralManagerDelegate {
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
        let advertisedName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let peripheralName = peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let devName = (peripheralName?.isEmpty == false ? peripheralName : nil)
            ?? (advertisedName?.isEmpty == false ? advertisedName : nil)
        if let filter = advertisementFilter, !filter(endpoint, devName) { return }

        if let old = self.activePeripheral, old.identifier != peripheral.identifier {
            if old.state == .connecting || old.state == .connected {
                central.cancelPeripheralConnection(old)
            }
            self.clearDiscoveredCharacteristics()
        }

        // Retain peripheral for GATT connection
        self.activePeripheral = peripheral
        peripheral.delegate = self

        if isProbing {
            stop()
            onEndpoint?(endpoint, RSSI.intValue, devName)
        }

        // If any GATT requests are waiting, live sync or clip notifications,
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
