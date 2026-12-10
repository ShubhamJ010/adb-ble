import AdbBleControl
import Foundation

extension AppModel {

    // MARK: - AI Agentic Control Server

    func applyControlServerState() {
        if aiAgentControlEnabled {
            if controlServer == nil {
                controlServer = ControlServer { [weak self] request, caller in
                    guard let self else {
                        return .failure(
                            id: request.id,
                            method: request.method,
                            code: "app_terminating",
                            message: "AdbBle is shutting down",
                            exitCode: 2
                        )
                    }
                    return await self.handleControlRequest(request, caller: caller)
                }
            }
            controlServer?.start()
        } else {
            stopCaffeinate(reason: "agent control disabled")
            controlServer?.stop()
            controlServer = nil
        }
    }

    @MainActor
    func handleControlRequest(_ request: ControlRequest, caller: String) async -> ControlResponse {
        guard aiAgentControlEnabled else {
            return .failure(
                id: request.id,
                method: request.method,
                code: "disabled",
                message: "Local AI agent control is disabled in AdbBle Settings",
                exitCode: 2
            )
        }

        appendLog("cli · \(request.method) (\(caller))")

        let descriptor = ControlCommandSchema.descriptor(for: request.method)

        // Idempotent replay: a retried mutating call returns the stored
        // response instead of executing twice (e.g. duplicate share sends).
        let cacheKey = request.idempotencyKey.map { "\(request.method)\u{1F}\($0)" }
        if let cacheKey, let cached = controlIdempotencyCache[cacheKey] {
            return ControlResponse(id: request.id, ok: cached.ok, result: cached.result, error: cached.error, meta: cached.meta)
        }

        if request.dryRun {
            if let failure = validateControlRequest(request, descriptor: descriptor) {
                return failure
            }
            return .success(id: request.id, method: request.method, result: [
                "dryRun": .bool(true),
                "valid": .bool(true),
                "method": .string(request.method),
                "mutating": .bool(descriptor?.mutating ?? false),
                "requiresConfirmation": .bool(descriptor?.destructive ?? false)
            ])
        }

        if descriptor?.destructive == true, !request.confirm {
            return .failure(
                id: request.id,
                method: request.method,
                code: "confirmation_required",
                message: "'\(request.method)' is destructive — retry with --yes to confirm",
                exitCode: 1,
                retryable: false
            )
        }

        let response = await executeControlRequest(request, descriptor: descriptor)

        if let cacheKey, descriptor?.mutating == true {
            // Cache terminal answers only; retryable failures must re-execute.
            if response.ok || !(response.error?.retryable ?? false) {
                if controlIdempotencyCache.count >= 128 { controlIdempotencyCache.removeAll(keepingCapacity: true) }
                controlIdempotencyCache[cacheKey] = response
            }
        }
        return response
    }

    /// Boundary validation shared by `--dry-run` and execution: required
    /// params (from the typed schema), BLE state, and local path existence.
    /// Returns a failure response, or nil when valid.
    @MainActor
    private func validateControlRequest(
        _ request: ControlRequest,
        descriptor: ControlCommandDescriptor?
    ) -> ControlResponse? {
        guard let descriptor else {
            return .failure(id: request.id, method: request.method, code: "unknown_method", message: "Unknown method '\(request.method)'", exitCode: 1)
        }
        for param in descriptor.params where param.required {
            guard let value = request.params[param.name], value != .null else {
                return .failure(id: request.id, method: request.method, code: "invalid_params", message: "Missing required param '\(param.name)'", exitCode: 1)
            }
            if param.name == "paths" {
                let rawPaths = value.arrayValue?.compactMap(\.stringValue) ?? []
                guard !rawPaths.isEmpty else {
                    return .failure(id: request.id, method: request.method, code: "invalid_params", message: "Missing non-empty 'paths' array", exitCode: 1)
                }
                for path in rawPaths {
                    let expanded = (path as NSString).expandingTildeInPath
                    guard FileManager.default.fileExists(atPath: expanded) else {
                        return .failure(id: request.id, method: request.method, code: "file_not_found", message: "Path does not exist: \(expanded)", exitCode: 1)
                    }
                }
            }
        }
        let needsBle = ["adb.fetch_port", "adb.connect", "mount", "share.send", "share.download", "caffeinate.on"]
        if needsBle.contains(request.method), !isGattConnected {
            return .failure(id: request.id, method: request.method, code: "ble_disconnected", message: "Phone BLE link is not connected", exitCode: 3)
        }
        if request.method == "caffeinate.on", screenLockedProvider() {
            return .failure(id: request.id, method: request.method, code: "screen_locked", message: "Mac screen is locked; unlock before keeping display awake", exitCode: 1)
        }
        return nil
    }

    @MainActor
    private func executeControlRequest(
        _ request: ControlRequest,
        descriptor: ControlCommandDescriptor?
    ) async -> ControlResponse {
        switch request.method {
        case "status":
            return .success(id: request.id, method: request.method, result: buildStatusPayload())

        case "schema":
            let encoder = JSONEncoder()
            if let data = try? encoder.encode(ControlCommandSchema.all),
               let items = try? JSONDecoder().decode(JSONValue.self, from: data) {
                return .success(id: request.id, method: request.method, result: [
                    "schemaVersion": .string(ControlSocketConfig.schemaVersion),
                    "commands": items
                ])
            }
            return .failure(id: request.id, method: request.method, code: "encode_error", message: "Failed to encode schema")

        case "adb.fetch_port":
            return await handleAdbFetchPort(id: request.id, method: request.method)

        case "adb.connect":
            return await handleAdbConnect(id: request.id, method: request.method)

        case "adb.disconnect":
            // Same path as the UI Disconnect button (flags + close sequence).
            adbDisconnect()
            return .success(id: request.id, method: request.method, result: [
                "disconnected": .bool(true),
                "adbState": .string("idle")
            ])

        case "mount":
            if isStorageMounted, let mountPath = storageMountPath {
                return .success(id: request.id, method: request.method, result: [
                    "mounted": .bool(true),
                    "alreadyMounted": .bool(true),
                    "path": .string(mountPath)
                ])
            }
            guard isGattConnected else {
                return .failure(
                    id: request.id,
                    method: request.method,
                    code: "ble_disconnected",
                    message: "Phone BLE link is not connected",
                    exitCode: 3
                )
            }
            mountStorage()
            // mountStorage is async fire-and-forget; wait for it to settle so
            // agents get a real path or a real failure, never a premature ok.
            let deadline = Date().addingTimeInterval(30)
            while isStorageBusy && !isStorageMounted && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(250))
            }
            if isStorageMounted, let mountPath = storageMountPath {
                return .success(id: request.id, method: request.method, result: [
                    "mounted": .bool(true),
                    "alreadyMounted": .bool(false),
                    "path": .string(mountPath)
                ])
            }
            return .failure(
                id: request.id,
                method: request.method,
                code: "mount_failed",
                message: storageError ?? errorText ?? "Storage mount did not complete",
                exitCode: 1
            )

        case "unmount":
            unmountStorage()
            return .success(id: request.id, method: request.method, result: [
                "mounted": .bool(false)
            ])

        case "share.send":
            guard isGattConnected else {
                return .failure(
                    id: request.id,
                    method: request.method,
                    code: "ble_disconnected",
                    message: "Phone BLE link is not connected",
                    exitCode: 3
                )
            }
            let rawPaths = request.params["paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
            guard !rawPaths.isEmpty else {
                return .failure(
                    id: request.id,
                    method: request.method,
                    code: "invalid_params",
                    message: "Missing non-empty 'paths' array",
                    exitCode: 1
                )
            }
            let urls = rawPaths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            for url in urls where !FileManager.default.fileExists(atPath: url.path) {
                return .failure(
                    id: request.id,
                    method: request.method,
                    code: "file_not_found",
                    message: "Path does not exist: \(url.path)",
                    exitCode: 1
                )
            }
            shareToPhone(urls)
            return .success(id: request.id, method: request.method, result: [
                "started": .bool(true),
                "count": .int(urls.count)
            ])

        case "share.download":
            guard isGattConnected else {
                return .failure(
                    id: request.id,
                    method: request.method,
                    code: "ble_disconnected",
                    message: "Phone BLE link is not connected",
                    exitCode: 3
                )
            }
            downloadAllShares()
            return .success(id: request.id, method: request.method, result: [
                "started": .bool(true),
                "pendingShares": .int(phoneShareCount)
            ])

        case "logs":
            let requestedTail = request.params["tail"]?.intValue ?? 40
            let tail = min(200, max(1, requestedTail))
            let entries = PersistentLogStore.shared.loadRecentEntries(limit: tail)
            let lines = entries.map { JSONValue.string("[\($0.timeText)] \($0.text)") }
            return .success(id: request.id, method: request.method, result: [
                "count": .int(lines.count),
                "lines": .array(lines)
            ])

        case "caffeinate.on":
            let requestedTTL = request.params["ttl"]?.intValue
            switch startCaffeinate(requestedTTL: requestedTTL) {
            case .success(let grant):
                let iso = ISO8601DateFormatter().string(from: grant.expiresAt)
                return .success(id: request.id, method: request.method, result: [
                    "active": .bool(true),
                    "expiresAt": .string(iso),
                    "ttlSeconds": .int(grant.ttlSeconds),
                    "clamped": .bool(grant.clamped)
                ])
            case .failure(let err):
                return ControlResponse(id: request.id, ok: false, result: nil, error: err.controlError, meta: ControlMeta(method: request.method))
            }

        case "caffeinate.off":
            stopCaffeinate(reason: "cli")
            return .success(id: request.id, method: request.method, result: [
                "active": .bool(false)
            ])

        default:
            return .failure(
                id: request.id,
                method: request.method,
                code: "unknown_method",
                message: "Unknown method '\(request.method)'",
                exitCode: 1
            )
        }
    }

    // MARK: - Helpers

    private func buildStatusPayload() -> [String: JSONValue] {
        var result: [String: JSONValue] = [
            "bleConnected": .bool(isGattConnected),
            "bluetoothReady": .bool(bluetoothOK),
            "adbConnected": .bool(isAdbConnected),
            "adbConnecting": .bool(isAdbConnecting),
            "storageMounted": .bool(isStorageMounted),
            "storageBusy": .bool(isStorageBusy),
            "pendingShares": .int(phoneShareCount),
            "caffeinateActive": .bool(isCaffeinateActive),
            "socketPath": .string(ControlSocketConfig.socketURL.path)
        ]
        if let caffeinateExpiresAt {
            result["caffeinateExpiresAt"] = .string(ISO8601DateFormatter().string(from: caffeinateExpiresAt))
        }
        if let name = deviceName {
            result["deviceName"] = .string(name)
        }
        if let battery = batteryPct {
            result["batteryPercent"] = .int(battery)
        }
        if let endpoint {
            result["ip"] = .string(endpoint.ip)
            result["port"] = .int(endpoint.port)
            if endpoint.hasAdb {
                result["serial"] = .string(endpoint.address)
            }
        }
        if let mountPath = storageMountPath {
            result["mountPath"] = .string(mountPath)
        }
        if let errorText {
            result["lastError"] = .string(errorText)
        }
        return result
    }

    @MainActor
    private func handleAdbFetchPort(id: String, method: String) async -> ControlResponse {
        guard isGattConnected else {
            return .failure(
                id: id,
                method: method,
                code: "ble_disconnected",
                message: "Phone BLE link is not connected",
                exitCode: 3
            )
        }
        do {
            // Shared async endpoint fetch (same path as on-demand ADB tasks).
            let resolved = try await requestAdbEndpointForTask()
            endpoint = resolved
            appendLog("received ADB endpoint: \(resolved.address)")
            return .success(id: id, method: method, result: [
                "ip": .string(resolved.ip),
                "port": .int(resolved.port),
                "serial": .string(resolved.address)
            ])
        } catch {
            return adbControlFailure(id: id, method: method, error: error, fallbackCode: "fetch_port_failed")
        }
    }

    @MainActor
    private func handleAdbConnect(id: String, method: String) async -> ControlResponse {
        if isAdbConnected, let endpoint, endpoint.hasAdb {
            return .success(id: id, method: method, result: [
                "ip": .string(endpoint.ip),
                "port": .int(endpoint.port),
                "serial": .string(endpoint.address),
                "alreadyConnected": .bool(true)
            ])
        }
        guard isGattConnected else {
            return .failure(
                id: id,
                method: method,
                code: "ble_disconnected",
                message: "Phone BLE link is not connected",
                exitCode: 3
            )
        }

        guard !isOnDemandAdbBusy else {
            return .failure(id: id, method: method, code: "adb_busy", message: "Another ADB session is already opening", exitCode: 1, retryable: true)
        }

        do {
            isAdbConnecting = true
            errorText = nil
            // Shared transport opener: fetch fresh port, connect, one retry
            // on a stale port (same logic on-demand tasks use).
            let active = try await openAdbTransport(
                label: "cli adb connect",
                onPhase: { _ in },
                onStartedAdb: { hasStartedAdb = true }
            )
            isAdbConnected = true
            isAdbConnecting = false
            lastSync = Date()
            ensureAdbTracking()
            ble.reportAdbConnectionState(true)
            appendLog("adb connected \(active.address)")

            return .success(id: id, method: method, result: [
                "ip": .string(active.ip),
                "port": .int(active.port),
                "serial": .string(active.address),
                "alreadyConnected": .bool(false)
            ])
        } catch {
            isAdbConnected = false
            isAdbConnecting = false
            errorText = error.localizedDescription
            appendLog("adb error · \(error.localizedDescription)")
            return adbControlFailure(id: id, method: method, error: error, fallbackCode: "adb_connect_failed")
        }
    }

    /// Maps shared ADB-path errors to exit codes: 3 only for a lost BLE link,
    /// 1 for everything else (missing Wi-Fi IP is not a BLE disconnect).
    @MainActor
    private func adbControlFailure(id: String, method: String, error: Error, fallbackCode: String) -> ControlResponse {
        if let onDemand = error as? OnDemandAdbError {
            switch onDemand {
            case .noWifi:
                return .failure(id: id, method: method, code: "wifi_ip_missing", message: "Android Wi-Fi IP missing — connect Android & Mac to same Wi-Fi", exitCode: 1)
            case .linkUnavailable:
                return .failure(id: id, method: method, code: "ble_disconnected", message: "Phone BLE link is not connected", exitCode: 3)
            case .busy:
                return .failure(id: id, method: method, code: "adb_busy", message: onDemand.localizedDescription, exitCode: 1, retryable: true)
            default:
                return .failure(id: id, method: method, code: fallbackCode, message: onDemand.localizedDescription, exitCode: 1)
            }
        }
        if !isGattConnected {
            return .failure(id: id, method: method, code: "ble_disconnected", message: "Phone BLE link is not connected", exitCode: 3)
        }
        return .failure(id: id, method: method, code: fallbackCode, message: error.localizedDescription, exitCode: 1)
    }
}
