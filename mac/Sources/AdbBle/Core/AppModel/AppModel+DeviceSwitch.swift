import Foundation

/// Best-effort switching between phones paired with this Mac. The BLE link
/// accepts one phone at a time, so switching disconnects the current link,
/// filters advertisements to the chosen phone, and falls back to the normal
/// reconnect path when the phone is not found.
extension AppModel {
    /// Paired phone currently being looked up, if any.
    var switchingDeviceRecord: SetupDeviceRecord? {
        guard let switchingDeviceIdentity else { return nil }
        return setup.registry.first { $0.identity == switchingDeviceIdentity }
    }

    /// Paired phone record matching the active BLE link (name/model or IP), if any.
    var activeBlePairedDevice: SetupDeviceRecord? {
        if isGattConnected {
            return setup.registry.first { isCurrentPhone($0) }
        }
        return setup.registry.first { recordMatches($0, name: deviceName, endpoint: endpoint) }
    }

    /// Friendly name of the phone currently being targeted or retried.
    var reconnectTargetName: String? {
        if let target = switchingDeviceRecord { return target.name }
        if let name = deviceName, !name.isEmpty { return name }
        if let active = activeBlePairedDevice { return active.name }
        return setup.registry.first?.name
    }

    /// True when `record` matches the phone this Mac is linked to now.
    func isCurrentPhone(_ record: SetupDeviceRecord) -> Bool {
        guard isGattConnected else { return false }
        return recordMatches(record, name: deviceName, endpoint: endpoint)
    }

    /// Switch the BLE link to a paired phone. ADB is left alone (independent of BLE).
    func switchToDevice(_ record: SetupDeviceRecord) {
        guard !isCurrentPhone(record) else { return }
        guard bluetoothOK else {
            deviceSwitchNotice = "Bluetooth is off"
            scheduleSwitchNoticeClear()
            return
        }
        switchFallbackWork?.cancel()
        switchNoticeWork?.cancel()
        deviceSwitchNotice = nil
        switchingDeviceIdentity = record.identity
        appendLog("switch phone · \(record.name)")
        ble.advertisementFilter = { [weak self] endpoint, name in
            self?.switchTargetMatches(record, endpoint: endpoint, advertisedName: name) ?? true
        }
        // Set phase before disconnectGatt so handleGattStatus(false) does not
        // kick off an unfiltered reconnect while we target the chosen phone.
        smartLinkPhase = .reconnecting
        ble.stop()
        if isGattConnected {
            ble.disconnectGatt()
        }
        cancelReconnect()
        backoffStep = 0
        let probeTimeout = max(10, timeout)
        if wantsLiveLink {
            beginLinkSession(reason: "switch to \(record.name)")
        } else {
            probeSmartLink(timeout: probeTimeout, successLog: "switched")
        }
        armSwitchFallback(for: record, after: probeTimeout)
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
    func finishDeviceSwitch(matched: Bool) {
        switchFallbackWork?.cancel()
        switchFallbackWork = nil
        let hadTarget = switchingDeviceIdentity != nil
        switchingDeviceIdentity = nil
        ble.advertisementFilter = nil
        if matched, hadTarget {
            appendLog("switched phone · \(deviceName ?? "connected")")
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

    private func armSwitchFallback(for record: SetupDeviceRecord, after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.switchingDeviceIdentity == record.identity else { return }
            self.switchFallbackWork = nil
            self.appendLog("switch phone · \(record.name) not found; falling back")
            self.switchingDeviceIdentity = nil
            self.ble.advertisementFilter = nil
            self.deviceSwitchNotice = "Could not reach \(record.name). Falling back to available phone."
            self.forceReconnectSmartLink()
            self.scheduleSwitchNoticeClear()
        }
        switchFallbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleSwitchNoticeClear() {
        switchNoticeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.deviceSwitchNotice = nil
            self?.switchNoticeWork = nil
        }
        switchNoticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    private func serialHost(_ serial: String) -> String? {
        guard let endpoint = Endpoint(address: serial), endpoint.isUsable else { return nil }
        return endpoint.ip
    }
}
