import Foundation

extension DeviceStore {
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
        guard let d = dependencies, !isAdbConnecting else { return }
        isAdbConnecting = true
        isAdbFetching = !connectAfter
        isAdbHeldForScreenOn = false
        isAdbHeldFetchOnly = false
        errorText = nil
        if !isRetry {
            appendLog(connectAfter ? "requesting ADB from Android…" : "fetching ADB port from Android…")
        }

        d.requestAdbPort { [weak self] result in
            guard let self, let d = self.dependencies else { return }
            switch result {
            case .success(let info):
                let resolvedIp = info.ip ?? d.endpoint()?.ip
                self.appendLog("received ADB endpoint: \(resolvedIp ?? "?"):\(info.port)")
                guard let currentIp = resolvedIp, currentIp != "0.0.0.0", !currentIp.isEmpty else {
                    self.isAdbConnecting = false
                    self.isAdbFetching = false
                    self.errorText = "Android Wi-Fi IP missing — connect Android & Mac to same Wi-Fi"
                    self.appendLog("adb endpoint failed · Android Wi-Fi IP missing")
                    return
                }
                let updated = Endpoint(ip: currentIp, port: info.port)
                d.setEndpoint(updated)
                if connectAfter {
                    self.adbConnect(allowRecovery: allowAdbRecovery)
                } else {
                    self.isAdbConnecting = false
                    self.isAdbFetching = false
                    self.appendLog("adb endpoint ready: \(updated.address) · tap Connect")
                }
            case .failure(let err):
                self.isAdbConnecting = false
                self.isAdbFetching = false
                let isSetupError: Bool
                switch self.adbState {
                case .noWifi, .noShizukuApp, .shizukuStopped, .shizukuNoPermission:
                    isSetupError = true
                default:
                    isSetupError = false
                }
                if !d.isPhoneScreenOn() && d.isGattConnected() && !isSetupError {
                    self.isAdbHeldForScreenOn = true
                    self.isAdbHeldFetchOnly = !connectAfter
                    self.errorText = nil
                    self.appendLog("adb waiting · Android screen off")
                    return
                }
                if !isRetry && !isSetupError {
                    d.retryAfterReconnect { [weak self] in
                        self?.requestAdbEndpoint(
                            connectAfter: connectAfter,
                            allowAdbRecovery: allowAdbRecovery,
                            isRetry: true
                        )
                    }
                }
                self.errorText = err.localizedDescription
                self.appendLog("adb request failed · \(err.localizedDescription)")
            }
        }
    }
}
