import AdbBleControl
import Foundation

extension AppModel {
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
            scheduleControlEnsureTimer()
        } else {
            cancelControlEnsureTimer()
            stopCaffeinate(reason: "agent control disabled")
            controlServer?.stop()
            controlServer = nil
        }
    }

    /// Create the server if needed and rebind `control.sock` when it
    /// vanished under a still-running one (external unlink / stolen path),
    /// without touching the toggle state. No-op while disabled. Called on
    /// system wake, app activation, and the periodic health check below.
    /// Unlike `applyControlServerState()`'s disabled branch, this never
    /// stops caffeinate or tears the server down.
    func ensureControlServer() {
        guard aiAgentControlEnabled else { return }
        applyControlServerState()
    }

    /// Self-rescheduling health check (caffeinate-timer pattern): each fire
    /// re-enters `applyControlServerState()`, which re-arms the next one.
    /// Runs only while agent control is enabled; the disabled branch and
    /// `stopControlEnsureTimer()` cancel it.
    func scheduleControlEnsureTimer() {
        cancelControlEnsureTimer()
        let work = DispatchWorkItem { [weak self] in
            self?.ensureControlServer()
        }
        controlEnsureTimerWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .seconds(Int(Self.controlEnsureInterval)),
            execute: work
        )
    }

    func cancelControlEnsureTimer() {
        controlEnsureTimerWork?.cancel()
        controlEnsureTimerWork = nil
    }

    @MainActor
    func handleControlRequest(_ request: ControlRequest, caller: String) async -> ControlResponse {
        let started = Date()
        let response = await handleControlRequestInner(request, caller: caller)
        let latencyMs = Int(Date().timeIntervalSince(started) * 1000)
        return ControlResponse(
            id: response.id, ok: response.ok, result: response.result, error: response.error,
            next: response.next,
            meta: ControlMeta(schemaVersion: response.meta.schemaVersion, method: response.meta.method, latencyMs: latencyMs)
        )
    }

    @MainActor
    func handleControlRequestInner(_ request: ControlRequest, caller: String) async -> ControlResponse {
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

        // Idempotency keys are mutating-only: a key on a read is a caller
        // bug, never a silent no-op.
        if request.idempotencyKey != nil, descriptor?.mutating == false {
            return .failure(
                id: request.id, method: request.method, code: "invalid_params",
                message: "'\(request.method)' is a read command — --idempotency-key applies only to mutating commands",
                exitCode: 1, retryable: false
            )
        }

        if let dryRun = await handleDryRunRequest(request, descriptor: descriptor) {
            return dryRun
        }

        // Idempotent replay: a retried mutating call returns the stored
        // response instead of executing twice (e.g. duplicate share sends).
        // The slot is bound to its params+confirm: same key + changed input
        // is a conflict, never a silent replay of the wrong result. Dry-run
        // never reaches here, so it can neither replay nor poison a slot.
        let cacheKey = request.idempotencyKey.map { "\(request.method)\u{1F}\($0)" }
        let fingerprint = Self.controlParamsFingerprint(request)
        if let cacheKey, let cached = controlIdempotencyCache[cacheKey] {
            if Date().timeIntervalSince(cached.storedAt) > Self.controlIdempotencyTTL {
                controlIdempotencyCache.removeValue(forKey: cacheKey)
            } else if cached.paramsFingerprint == fingerprint {
                let stored = cached.response
                return ControlResponse(id: request.id, ok: stored.ok, result: stored.result, error: stored.error, next: stored.next, meta: stored.meta)
            } else {
                return .failure(
                    id: request.id, method: request.method, code: "idempotency_conflict",
                    message: "'\(request.method)' with this --idempotency-key already ran with different params",
                    exitCode: 1, retryable: false
                )
            }
        }

        if descriptor?.destructive == true, !request.confirm {
            return .failure(
                id: request.id, method: request.method, code: "confirmation_required",
                message: "'\(request.method)' is destructive — retry with --yes to confirm",
                exitCode: 1,
                retryable: false
            )
        }

        // Execute-path boundary validation (same check dry-run runs): typed
        // required params, files.* bounds, descriptor-driven BLE gate.
        if let failure = validateControlRequest(request, descriptor: descriptor) {
            return failure
        }

        let response = await executeControlRequest(request, descriptor: descriptor)

        if let cacheKey, descriptor?.mutating == true {
            // Cache terminal answers only; retryable failures must re-execute.
            if response.ok || !(response.error?.retryable ?? false) {
                let now = Date()
                controlIdempotencyCache = controlIdempotencyCache.filter {
                    now.timeIntervalSince($0.value.storedAt) <= Self.controlIdempotencyTTL
                }
                if controlIdempotencyCache.count >= Self.controlIdempotencyCapacity,
                   let oldest = controlIdempotencyCache.min(by: { $0.value.storedAt < $1.value.storedAt }) {
                    controlIdempotencyCache.removeValue(forKey: oldest.key)
                }
                controlIdempotencyCache[cacheKey] = ControlIdempotencyEntry(
                    response: response, paramsFingerprint: fingerprint, storedAt: now
                )
            }
        }
        return response
    }
    @MainActor
    private func handleDryRunRequest(
        _ request: ControlRequest,
        descriptor: ControlCommandDescriptor?
    ) async -> ControlResponse? {
        guard request.dryRun, request.method != "sync.add", request.method != "sync.run" else {
            return nil
        }
        if let failure = validateControlRequest(request, descriptor: descriptor) {
            return failure
        }
        var preview = dryRunPreview(request)
        if let phonePreview = await dryRunPhonePreview(request) {
            for (key, value) in phonePreview { preview[key] = value }
        }
        return .success(id: request.id, method: request.method, result: preview)
    }

    private func dryRunPreview(_ request: ControlRequest) -> [String: JSONValue] {
        var preview: [String: JSONValue] = [
            "dryRun": .bool(true),
            "valid": .bool(true),
            "method": .string(request.method),
            "mutating": .bool(ControlCommandSchema.descriptor(for: request.method)?.mutating ?? false),
            "requiresConfirmation": .bool(ControlCommandSchema.descriptor(for: request.method)?.destructive ?? false),
            "requiresBle": .bool(ControlCommandSchema.descriptor(for: request.method)?.requiresBle ?? false),
            "params": .object(request.params)
        ]
        switch request.method {
        case "files.download":
            let dest = request.params["dest"]?.stringValue.map { ($0 as NSString).expandingTildeInPath }
                ?? ("~/Downloads" as NSString).expandingTildeInPath
            preview["dest"] = .string(dest)
            preview["overwrite"] = .bool(request.params["overwrite"]?.boolValue ?? false)
        case "files.upload":
            preview["dest"] = .string(request.params["dest"]?.stringValue ?? "/Download")
            preview["overwrite"] = .bool(request.params["overwrite"]?.boolValue ?? false)
        case "setup":
            let intent = request.params["intent"]?.stringValue ?? "add"
            preview["intent"] = .string(intent)
            preview["requiresConfirmation"] = .bool(intent == "reinstall")
        case "mount":
            preview["headless"] = .bool(request.params["headless"]?.boolValue ?? false)
            preview["alreadyServing"] = .bool(storageServer?.loopbackURL != nil)
            preview["mounted"] = .bool(isStorageMounted)
            if let url = storageServer?.loopbackURL {
                preview["url"] = .string(url)
                preview["port"] = .int(Int(storageServer?.port ?? 0))
            }
            if let mountPath = storageMountPath {
                preview["path"] = .string(mountPath)
            }
        default:
            break
        }
        return preview
    }

    private func dryRunPhonePreview(_ request: ControlRequest) async -> [String: JSONValue]? {
        let checkPaths: [String]
        switch request.method {
        case "files.list", "files.stat":
            checkPaths = [request.params["path"]?.stringValue ?? "/"]
        case "files.download" where request.params["waiting"]?.boolValue != true:
            checkPaths = (request.params["paths"]?.arrayValue ?? []).compactMap { $0.stringValue }
        default:
            checkPaths = []
        }
        guard !checkPaths.isEmpty else { return nil }
        guard let fs = phoneFs else {
            return ["phoneCheckError": .string("phone file server not serving — dry-run does not wake it")]
        }
        enum CheckOutcome { case done(missing: [String]); case failed(String) }
        let outcome: CheckOutcome = await withTaskGroup(of: CheckOutcome.self) { group in
            group.addTask { [fs] in
                var missing: [String] = []
                for path in checkPaths {
                    do {
                        _ = try await fs.stat(path)
                    } catch FsError.failed(404) {
                        missing.append(path)
                    } catch {
                        return .failed(error.localizedDescription)
                    }
                }
                return .done(missing: missing)
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(4))
                return .failed("phone check timed out after 4s")
            }
            let first = await group.next() ?? .failed("phone check cancelled")
            group.cancelAll()
            return first
        }
        switch outcome {
        case .done(let missing):
            var result: [String: JSONValue] = ["phoneExists": .bool(missing.isEmpty)]
            if !missing.isEmpty {
                result["missing"] = .array(missing.map { .string($0) })
            }
            return result
        case .failed(let message):
            return ["phoneCheckError": .string(message)]
        }
    }


    /// Params+confirm fingerprint for the idempotency binding — sorted-key
    /// JSON of the exact inputs (a fingerprint for equality, stored verbatim).
    static func controlParamsFingerprint(_ request: ControlRequest) -> String {
        let material: [String: JSONValue] = [
            "params": .object(request.params),
            "confirm": .bool(request.confirm),
            "wait": .bool(request.wait)
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(material), let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text
    }

    /// The one `ble_disconnected` failure (exit 3, retryable by code map).
    func bleFailure(id: String, method: String) -> ControlResponse {
        .failure(id: id, method: method, code: "ble_disconnected",
                 message: "Phone BLE link is not connected", exitCode: 3)
    }

    /// Boundary validation shared by `--dry-run` and execution: required
    /// params (from the typed schema), BLE state, and local path existence.
    /// Returns a failure response, or nil when valid.
}
