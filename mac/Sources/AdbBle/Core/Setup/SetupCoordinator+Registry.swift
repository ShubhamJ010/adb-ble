import Foundation
import Observation

extension SetupCoordinator {
    func register(_ device: AdbDevice) {
        let record = SetupDeviceRecord(
            identity: device.identity,
            serial: device.serial,
            name: device.displayName,
            model: device.model ?? "",
            pairedAt: Date()
        )
        registry.removeAll { $0.matches(device) }
        registry.insert(record, at: 0)
        lastSetup = record
        saveRegistry()
    }

    /// Upgrades legacy host-keyed records to the phone's hardware ID once seen
    /// over ADB and refreshes the displayed serial if the phone moved IP/port.
    func migrateRegistryRecords(for devices: [AdbDevice]) {
        var changed = false
        var updated = registry
        for device in devices where device.isReady {
            for index in updated.indices where updated[index].matches(device) {
                let current = updated[index]
                let newIdentity = device.identity
                if current.identity != newIdentity || current.serial != device.serial {
                    updated[index] = SetupDeviceRecord(
                        identity: newIdentity,
                        serial: device.serial,
                        name: current.name,
                        model: current.model,
                        pairedAt: current.pairedAt
                    )
                    changed = true
                }
            }
        }
        guard changed else { return }
        registry = Self.merged(updated)
        saveRegistry()
    }

    /// One record per identity, newest wins. Collapses the same phone saved
    /// more than once before the key ignored the wireless port.
    static func merged(_ records: [SetupDeviceRecord]) -> [SetupDeviceRecord] {
        var newest: [String: SetupDeviceRecord] = [:]
        for record in records {
            if let kept = newest[record.identity], kept.pairedAt >= record.pairedAt {
                continue
            }
            newest[record.identity] = record
        }
        return newest.values.sorted { $0.pairedAt > $1.pairedAt }
    }

    func saveRegistry() {
        guard let data = try? JSONEncoder().encode(registry) else { return }
        defaults.set(data, forKey: SetupConfig.devicesKey)
    }
}
