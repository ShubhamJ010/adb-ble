import Foundation
import Observation

/// Best-effort switching between phones paired with this Mac. The BLE link
/// accepts one phone at a time, so switching disconnects the current link,
/// filters advertisements to the chosen phone, and falls back to the normal
/// reconnect path when the phone is not found.
@Observable
final class DeviceSwitchStore {
    struct Dependencies {
        let registry: () -> [SetupDeviceRecord]
        let deviceName: () -> String?
        let endpoint: () -> Endpoint?
        let isConnected: () -> Bool
        let isBluetoothOn: () -> Bool
        let timeout: () -> TimeInterval
        let setAdvertisementFilter: (((Endpoint, String?) -> Bool)?) -> Void
        let beginSwitchLink: (String, TimeInterval) -> Void
        let forceReconnect: () -> Void
        let log: (String) -> Void
    }

    var switchingIdentity: String?
    var notice: String?
    @ObservationIgnored private var fallbackWork: DispatchWorkItem?
    @ObservationIgnored private var noticeWork: DispatchWorkItem?
    @ObservationIgnored private let dependencies: Dependencies

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    /// Paired phone currently being looked up, if any.
    var switchingRecord: SetupDeviceRecord? {
        guard let switchingIdentity else { return nil }
        return dependencies.registry().first { $0.identity == switchingIdentity }
    }

    /// Paired phone record matching the active BLE link (name/model or IP), if any.
    var activeBlePairedDevice: SetupDeviceRecord? {
        if dependencies.isConnected() {
            return dependencies.registry().first { isCurrentPhone($0) }
        }
        return dependencies.registry().first {
            recordMatches($0, name: dependencies.deviceName(), endpoint: dependencies.endpoint())
        }
    }

    /// Friendly name of the phone currently being targeted or retried.
    var reconnectTargetName: String? {
        if let target = switchingRecord { return target.name }
        if let name = dependencies.deviceName(), !name.isEmpty { return name }
        if let active = activeBlePairedDevice { return active.name }
        return dependencies.registry().first?.name
    }

    /// True when `record` matches the phone this Mac is linked to now.
    func isCurrentPhone(_ record: SetupDeviceRecord) -> Bool {
        guard dependencies.isConnected() else { return false }
        return recordMatches(record, name: dependencies.deviceName(), endpoint: dependencies.endpoint())
    }

    /// Switch the BLE link to a paired phone. ADB is left alone (independent of BLE).
    func switchToDevice(_ record: SetupDeviceRecord) {
        guard !isCurrentPhone(record) else { return }
        guard dependencies.isBluetoothOn() else {
            notice = "Bluetooth is off"
            scheduleNoticeClear()
            return
        }
        fallbackWork?.cancel()
        noticeWork?.cancel()
        notice = nil
        switchingIdentity = record.identity
        dependencies.log("switch phone · \(record.name)")
        dependencies.setAdvertisementFilter { [weak self] endpoint, name in
            self?.switchTargetMatches(record, endpoint: endpoint, advertisedName: name) ?? true
        }
        let probeTimeout = max(10, dependencies.timeout())
        dependencies.beginSwitchLink(record.name, probeTimeout)
        armFallback(for: record, after: probeTimeout)
    }

    /// True when an advertisement belongs to the switch target: name/model
    /// match, or the advertised Wi-Fi IP matches the record's last ADB host.
    func switchTargetMatches(
        _ record: SetupDeviceRecord,
        endpoint: Endpoint,
        advertisedName: String?
    ) -> Bool {
        recordMatches(record, name: advertisedName, endpoint: endpoint.isDiscovered ? endpoint : nil)
    }

    /// Called when the target phone answers (or the fallback reconnects).
    func finish(matched: Bool) {
        fallbackWork?.cancel()
        fallbackWork = nil
        let hadTarget = switchingIdentity != nil
        switchingIdentity = nil
        dependencies.setAdvertisementFilter(nil)
        if matched, hadTarget {
            dependencies.log("switched phone · \(dependencies.deviceName() ?? "connected")")
        }
    }

    private func recordMatches(_ record: SetupDeviceRecord, name rawName: String?, endpoint: Endpoint?) -> Bool {
        if let rawName {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !name.isEmpty {
                for candidate in [record.name, record.model] where !candidate.isEmpty {
                    let value = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if name == value { return true }
                }
            }
        }
        if let endpoint, let host = serialHost(record.serial), host == endpoint.ip {
            return true
        }
        return false
    }

    private func armFallback(for record: SetupDeviceRecord, after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.switchingIdentity == record.identity else { return }
            self.fallbackWork = nil
            self.dependencies.log("switch phone · \(record.name) not found; falling back")
            self.switchingIdentity = nil
            self.dependencies.setAdvertisementFilter(nil)
            self.notice = "Could not reach \(record.name). Falling back to available phone."
            self.dependencies.forceReconnect()
            self.scheduleNoticeClear()
        }
        fallbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleNoticeClear() {
        noticeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.notice = nil
            self?.noticeWork = nil
        }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    private func serialHost(_ serial: String) -> String? {
        guard let endpoint = Endpoint(address: serial), endpoint.isUsable else { return nil }
        return endpoint.ip
    }
}
