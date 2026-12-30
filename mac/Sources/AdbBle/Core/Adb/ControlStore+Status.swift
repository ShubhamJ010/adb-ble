import AdbBleControl
import Foundation

extension ControlStore {
    func buildStatusPayload() -> [String: JSONValue] {
        var result: [String: JSONValue] = [
            "bleConnected": .bool(link.isGattConnected),
            "bluetoothReady": .bool(link.bluetoothOK),
            "adbConnected": .bool(device.isAdbConnected),
            "adbConnecting": .bool(device.isAdbConnecting),
            "storageMounted": .bool(storage.isStorageMounted),
            "storageBusy": .bool(storage.isStorageBusy),
            "pendingShares": .int(transferStore.phoneShareCount),
            "caffeinateActive": .bool(caffeinate.isActive),
            "socketPath": .string(ControlSocketConfig.socketURL.path)
        ]
        if let expiresAt = caffeinate.expiresAt {
            result["caffeinateExpiresAt"] = .string(ISO8601DateFormatter().string(from: expiresAt))
        }
        if let name = device.deviceName {
            result["deviceName"] = .string(name)
        }
        if let battery = device.batteryPct {
            result["batteryPercent"] = .int(battery)
        }
        // Phone screen/foreground state (CB07 telemetry): omitted while
        // unknown, like batteryPercent. foregroundApp is the last-resumed
        // package — not visible while screenOn is false.
        if notifications.phoneScreenStateKnown {
            result["screenOn"] = .bool(notifications.isPhoneScreenOn)
        }
        if let phoneForegroundApp = notifications.phoneForegroundApp {
            result["foregroundApp"] = .string(phoneForegroundApp)
        }
        if let phonePreviousApp = notifications.phonePreviousApp {
            result["previousApp"] = .string(phonePreviousApp)
        }
        if let endpoint {
            result["ip"] = .string(endpoint.ip)
            result["port"] = .int(endpoint.port)
            if endpoint.hasAdb {
                result["serial"] = .string(endpoint.address)
            }
        }
        if let mountPath = storage.storageMountPath {
            result["mountPath"] = .string(mountPath)
        }
        if storage.isStorageHeadless {
            result["storageHeadless"] = .bool(true)
        }
        if let webdavUrl = storage.storageServer?.loopbackURL {
            result["webdavUrl"] = .string(webdavUrl)
        }
        if let macMediaState = media.macMediaState, !macMediaState.track.isEmpty {
            result["macMedia"] = .string(macMediaState.track)
        }
        if let activeStreamName = stream.activeStreamName {
            result["streamName"] = .string(activeStreamName)
            result["streaming"] = .bool(true)
        }
        if let errorText = device.errorText {
            result["lastError"] = .string(errorText)
        }
        if let transfer = transferStore.transfer {
            // Live transfer snapshot so agents can poll share completion
            // instead of scraping logs. Absent when no transfer has run.
            result["transfer"] = .object(transferSnapshot(transfer))
        }
        return result
    }

    @MainActor
    func handleAdbFetchPort(id: String, method: String) async -> ControlResponse {
        guard link.isGattConnected else {
            return bleFailure(id: id, method: method)
        }
        do {
            // Shared async endpoint fetch (same path as on-demand ADB tasks).
            let resolved = try await onDemand.requestAdbEndpointForTask()
            endpoint = resolved
            appendLog("received ADB endpoint: \(resolved.address)")
            return .success(id: id, method: method, result: [
                "ip": .string(resolved.ip),
                "port": .int(resolved.port),
                "serial": .string(resolved.address)
            ], next: ["adbble adb connect", "adb connect \(resolved.address)"])
        } catch {
            return adbControlFailure(id: id, method: method, error: error, fallbackCode: "fetch_port_failed")
        }
    }

    @MainActor
    func handleAdbConnect(id: String, method: String) async -> ControlResponse {
        if device.isAdbConnected, let endpoint, endpoint.hasAdb {
            return .success(id: id, method: method, result: [
                "ip": .string(endpoint.ip),
                "port": .int(endpoint.port),
                "serial": .string(endpoint.address),
                "alreadyConnected": .bool(true)
            ], next: ["adb -s \(endpoint.address) shell <command>"])
        }
        guard link.isGattConnected else {
            return bleFailure(id: id, method: method)
        }

        guard !onDemand.isOnDemandAdbBusy else {
            return .failure(id: id, method: method, code: "adb_busy", message: "Another ADB session is already opening", exitCode: 1, retryable: true)
        }

        do {
            device.isAdbConnecting = true
            device.errorText = nil
            // Shared transport opener: fetch fresh port, connect, one retry
            // on a stale port (same logic on-demand tasks use).
            let active = try await onDemand.openAdbTransport(
                label: "cli adb connect",
                onPhase: { _ in },
                onStartedAdb: { device.hasStartedAdb = true }
            )
            device.isAdbConnected = true
            device.isAdbConnecting = false
            device.lastSync = Date()
            device.ensureAdbTracking()
            ble.reportAdbConnectionState(true)
            appendLog("adb connected \(active.address)")

            return .success(id: id, method: method, result: [
                "ip": .string(active.ip),
                "port": .int(active.port),
                "serial": .string(active.address),
                "alreadyConnected": .bool(false)
            ], next: ["adb -s \(active.address) shell <command>"])
        } catch {
            device.isAdbConnected = false
            device.isAdbConnecting = false
            device.errorText = error.localizedDescription
            appendLog("adb error · \(error.localizedDescription)")
            return adbControlFailure(id: id, method: method, error: error, fallbackCode: "adb_connect_failed")
        }
    }

    /// Maps shared ADB-path errors to exit codes: 3 only for a lost BLE link,
    /// 1 for everything else (missing Wi-Fi IP is not a BLE disconnect).
    @MainActor
    func adbControlFailure(id: String, method: String, error: Error, fallbackCode: String) -> ControlResponse {
        if let onDemand = error as? OnDemandStore.OnDemandAdbError {
            switch onDemand {
            case .noWifi:
                return .failure(id: id, method: method, code: "wifi_ip_missing", message: "Android Wi-Fi IP missing — connect Android & Mac to same Wi-Fi", exitCode: 1)
            case .linkUnavailable:
                return bleFailure(id: id, method: method)
            case .busy:
                return .failure(id: id, method: method, code: "adb_busy", message: onDemand.localizedDescription, exitCode: 1, retryable: true)
            default:
                return .failure(id: id, method: method, code: fallbackCode, message: onDemand.localizedDescription, exitCode: 1)
            }
        }
        if !link.isGattConnected {
            return bleFailure(id: id, method: method)
        }
        return .failure(id: id, method: method, code: fallbackCode, message: error.localizedDescription, exitCode: 1)
    }
}
