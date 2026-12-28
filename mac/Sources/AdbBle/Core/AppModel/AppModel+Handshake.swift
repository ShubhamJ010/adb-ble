import AdbBleControl
import AppKit
import CoreBluetooth
import CryptoKit
import Foundation
import Network
import Observation

extension AppModel {
    func handleReply(_ endpoint: Endpoint, rssi: Int, name: String?) {
        stopProbing()
        self.rssi = rssi

        if endpoint.isDiscovered {
            let keepExistingAdbPort = isAdbConnected
                && !endpoint.hasAdb
                && self.endpoint?.ip == endpoint.ip
                && self.endpoint?.hasAdb == true
            if !keepExistingAdbPort {
                self.endpoint = endpoint
            }
        }
        if let name, !name.isEmpty {
            let chosen = ble.activePeripheralName ?? name
            self.deviceName = chosen
            if chosen.caseInsensitiveCompare("Android") != .orderedSame {
                self.setup.updateFriendlyName(chosen, forIP: self.endpoint?.ip)
            }
        }
        if switchingDeviceIdentity != nil {
            finishDeviceSwitch(matched: true)
        }
        lastSync = Date()
        errorText = nil

        if endpoint.hasAdb {
            appendLog("found \(endpoint.address) · \(rssi) dBm")
            // ADB is independent of the BLE link: only the Auto ADB setting
            // starts a connection, and never on top of an on-demand session.
            if autoConnect, !isAdbConnected, !isAdbConnecting, !isOnDemandAdbBusy,
               !isAdbAutoConnectBlocked {
                adbConnect()
            }
        } else if endpoint.isDiscovered {
            appendLog("found \(endpoint.ip) · \(rssi) dBm")
            // Try the cached port for this phone's IP before asking the phone
            // to re-enable wireless ADB; a failed cached connect fetches fresh.
            if autoConnect, !isAdbConnected, !isAdbConnecting, !isOnDemandAdbBusy,
               !isAdbAutoConnectBlocked, usableCachedAdbEndpoint?.ip == endpoint.ip {
                adbConnect()
            }
        } else {
            appendLog("found Android · \(rssi) dBm")
        }
        // The discovery callback owns GATT connect for every probe, so no
        // second connect is started here (it queued duplicate completions).
    }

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
        guard !isAdbConnecting else { return }
        isAdbConnecting = true
        isAdbFetching = !connectAfter
        isAdbHeldForScreenOn = false
        isAdbHeldFetchOnly = false
        errorText = nil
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
                    self.isAdbConnecting = false
                    self.isAdbFetching = false
                    self.errorText = "Android Wi-Fi IP missing — connect Android & Mac to same Wi-Fi"
                    self.appendLog("adb endpoint failed · Android Wi-Fi IP missing")
                    return
                }
                let updated = Endpoint(ip: currentIp, port: info.port)
                self.endpoint = updated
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
                if !self.isPhoneScreenOn && self.isGattConnected && !isSetupError {
                    self.isAdbHeldForScreenOn = true
                    self.isAdbHeldFetchOnly = !connectAfter
                    self.errorText = nil
                    self.appendLog("adb waiting · Android screen off")
                    return
                }
                if !isRetry && !isSetupError {
                    self.retryAfterReconnect { [weak self] in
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

    /// Explicitly connect GATT link to Android
    func connectGatt() {
        ble.ensureAdaptiveLink(timeout: 4) { [weak self] ok in
            self?.appendLog("auto gatt: \(ok ? "connected" : "failed")")
        }
    }

    func handleTimeout() {
        stopProbing()
        errorText = "Android did not answer in \(Int(timeout))s"
        appendLog("timeout · no reply")
    }


    func stopProbing() {
        isProbing = false
        probeStarted = nil
    }


    func appendLog(_ text: String) {
        let entry = LogEntry(time: Date(), text: text)
        logs.append(entry)
        if logs.count > Self.maxLogLines {
            logs.removeFirst(logs.count - Self.maxLogLines)
        }
        PersistentLogStore.shared.log(text, time: entry.time)
    }
}
