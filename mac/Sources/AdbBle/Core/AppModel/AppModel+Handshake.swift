import Foundation

extension AppModel {
    /// Manual ADB step one: ask the Android for its wireless ADB IP and port.
    /// Leaves the transport alone so the next tap can connect.
    func fetchAdbEndpoint(isRetry: Bool = false) {
        requestAdbEndpoint(connectAfter: false, isRetry: isRetry)
    }

    /// Asks the Android to enable wireless ADB, then connects in the same step.
    /// Used by setup and the screen-on retry, which expect a live transport.
    func enableAdb(allowAdbRecovery: Bool = true, isRetry: Bool = false) {
        requestAdbEndpoint(connectAfter: true, allowAdbRecovery: allowAdbRecovery, isRetry: isRetry)
    }

    /// One request path for both manual steps. `connectAfter` only decides
    /// whether the returned endpoint becomes a connection or stays on screen.
    func requestAdbEndpoint(
        connectAfter: Bool,
        allowAdbRecovery: Bool = true,
        isRetry: Bool = false
    ) {
        guard !device.isAdbConnecting else { return }
        device.isAdbConnecting = true
        device.isAdbFetching = !connectAfter
        device.isAdbHeldForScreenOn = false
        device.isAdbHeldFetchOnly = false
        device.errorText = nil
        if !isRetry {
            appendLog(connectAfter ? "requesting ADB from Android…" : "fetching ADB port from Android…")
        }

        ble.requestAdbPort { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let info):
                let resolvedIp = info.ip ?? self.endpoint?.ip
                self.appendLog("received ADB endpoint: \(resolvedIp ?? "?"):\(info.port)")
                guard let currentIp = resolvedIp, currentIp != "0.0.0.0", !currentIp.isEmpty else {
                    self.device.isAdbConnecting = false
                    self.device.isAdbFetching = false
                    self.device.errorText = "Android Wi-Fi IP missing — connect Android & Mac to same Wi-Fi"
                    self.appendLog("adb endpoint failed · Android Wi-Fi IP missing")
                    return
                }
                let updated = Endpoint(ip: currentIp, port: info.port)
                self.endpoint = updated
                if connectAfter {
                    self.adbConnect(allowRecovery: allowAdbRecovery)
                } else {
                    self.device.isAdbConnecting = false
                    self.device.isAdbFetching = false
                    self.appendLog("adb endpoint ready: \(updated.address) · tap Connect")
                }
            case .failure(let err):
                self.device.isAdbConnecting = false
                self.device.isAdbFetching = false
                let isSetupError: Bool
                switch self.device.adbState {
                case .noWifi, .noShizukuApp, .shizukuStopped, .shizukuNoPermission:
                    isSetupError = true
                default:
                    isSetupError = false
                }
                if !self.notifications.isPhoneScreenOn && self.link.isGattConnected && !isSetupError {
                    self.device.isAdbHeldForScreenOn = true
                    self.device.isAdbHeldFetchOnly = !connectAfter
                    self.device.errorText = nil
                    self.appendLog("adb waiting · Android screen off")
                    return
                }
                if !isRetry && !isSetupError {
                    self.link.retryAfterReconnect { [weak self] in
                        self?.requestAdbEndpoint(
                            connectAfter: connectAfter,
                            allowAdbRecovery: allowAdbRecovery,
                            isRetry: true
                        )
                    }
                }
                self.device.errorText = err.localizedDescription
                self.appendLog("adb request failed · \(err.localizedDescription)")
            }
        }
    }

    func appendLog(_ text: String) {
        let entry = LogEntry(time: Date(), text: text)
        device.logs.append(entry)
        if device.logs.count > Self.maxLogLines {
            device.logs.removeFirst(device.logs.count - Self.maxLogLines)
        }
        PersistentLogStore.shared.log(text, time: entry.time)
    }
}
