import AdbBleControl
import Foundation

/// One stored idempotency slot: terminal response + the params fingerprint
/// it ran with + when it ran (TTL below). Same key with different params
/// conflicts instead of silently replaying the wrong result.
struct ControlIdempotencyEntry {
    var response: ControlResponse
    var paramsFingerprint: String
    var storedAt: Date
}

extension AppModel {

    /// Replay window for `--idempotency-key`. Past this a retry re-executes.
    static let controlIdempotencyTTL: TimeInterval = 600
    static let controlIdempotencyCapacity = 128

    // MARK: - AI Agentic Control Server

    /// Cadence of the `control.sock` health check while agent control is on.
    /// Wake/activation ensures heal at lifecycle boundaries; this covers an
    /// unlink while the app sits awake, which neither trigger observes.
    static let controlEnsureInterval: TimeInterval = 30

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
    private func handleControlRequestInner(_ request: ControlRequest, caller: String) async -> ControlResponse {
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

        if request.dryRun && request.method != "sync.add" && request.method != "sync.run" {
            if let failure = validateControlRequest(request, descriptor: descriptor) {
                return failure
            }
            var preview: [String: JSONValue] = [
                "dryRun": .bool(true),
                "valid": .bool(true),
                "method": .string(request.method),
                "mutating": .bool(descriptor?.mutating ?? false),
                "requiresConfirmation": .bool(descriptor?.destructive ?? false),
                "requiresBle": .bool(descriptor?.requiresBle ?? false),
                "params": .object(request.params)
            ]
            // Resolved-dest preview so the caller sees exactly where bytes
            // would land.
            if request.method == "files.download" {
                let dest = request.params["dest"]?.stringValue.map { ($0 as NSString).expandingTildeInPath }
                    ?? ("~/Downloads" as NSString).expandingTildeInPath
                preview["dest"] = .string(dest)
                preview["overwrite"] = .bool(request.params["overwrite"]?.boolValue ?? false)
            } else if request.method == "files.upload" {
                preview["dest"] = .string(request.params["dest"]?.stringValue ?? "/Download")
                preview["overwrite"] = .bool(request.params["overwrite"]?.boolValue ?? false)
            } else if request.method == "setup" {
                let intent = request.params["intent"]?.stringValue ?? "add"
                preview["intent"] = .string(intent)
                preview["requiresConfirmation"] = .bool(intent == "reinstall")
            }
            // Mount preview: headless/Finder mode + live URL, so `--dry-run`
            // distinguishes the two mount shapes before anything starts.
            if request.method == "mount" {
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
            }
            // Phone-side existence, no-wake: stat only through an already
            // serving `phoneFs`. `fsClient()` would wake the phone server —
            // executing, which dry-run must never do. Only HTTP 404 counts
            // as missing; any other failure (incl. the 4s cap) yields
            // `phoneCheckError` and no verdict. Upload dest is not checked:
            // the real upload creates it (`ensureCollection`).
            let checkPaths: [String]
            switch request.method {
            case "files.list", "files.stat":
                checkPaths = [request.params["path"]?.stringValue ?? "/"]
            case "files.download" where request.params["waiting"]?.boolValue != true:
                checkPaths = (request.params["paths"]?.arrayValue ?? []).compactMap { $0.stringValue }
            default:
                checkPaths = []
            }
            if !checkPaths.isEmpty {
                if let fs = phoneFs {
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
                        preview["phoneExists"] = .bool(missing.isEmpty)
                        if !missing.isEmpty {
                            preview["missing"] = .array(missing.map { .string($0) })
                        }
                    case .failed(let message):
                        preview["phoneCheckError"] = .string(message)
                    }
                } else {
                    preview["phoneCheckError"] = .string("phone file server not serving — dry-run does not wake it")
                }
            }
            return .success(id: request.id, method: request.method, result: preview)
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

    /// Params+confirm fingerprint for the idempotency binding — sorted-key
    /// JSON of the exact inputs (a fingerprint for equality, stored verbatim).
    private static func controlParamsFingerprint(_ request: ControlRequest) -> String {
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
    @MainActor
    private func validateControlRequest(
        _ request: ControlRequest,
        descriptor: ControlCommandDescriptor?
    ) -> ControlResponse? {
        guard let descriptor else {
            return .failure(id: request.id, method: request.method, code: "unknown_method", message: "Unknown method '\(request.method)'", exitCode: 1)
        }
        // Generic schema-driven boundary checks: unknown names, JSON types,
        // enums, int ranges. Above-max rejects unless the descriptor opts
        // into clamping (handler clamps + signals `clamped:true`).
        func invalid(_ message: String) -> ControlResponse {
            .failure(id: request.id, method: request.method, code: "invalid_params", message: message, exitCode: 1)
        }
        let knownParams = Set(descriptor.params.map(\.name))
        for key in request.params.keys.sorted() where !knownParams.contains(key) {
            return invalid("Unknown param '\(key)' for '\(request.method)'")
        }
        for param in descriptor.params {
            guard let value = request.params[param.name], value != .null else { continue }
            switch param.type {
            case "int":
                guard let n = value.intValue else { return invalid("Param '\(param.name)' must be an integer") }
                if let minValue = param.minValue, n < minValue {
                    return invalid("Param '\(param.name)' must be >= \(minValue)")
                }
                if param.clamps != true, let maxValue = param.maxValue, n > maxValue {
                    return invalid("Param '\(param.name)' must be <= \(maxValue)")
                }
            case "string":
                guard let s = value.stringValue else { return invalid("Param '\(param.name)' must be a string") }
                if let enumValues = param.enumValues, !enumValues.contains(s) {
                    return invalid("Param '\(param.name)' must be \(enumValues.joined(separator: ", "))")
                }
            case "bool":
                guard value.boolValue != nil else { return invalid("Param '\(param.name)' must be a boolean") }
            case "[string]":
                guard let array = value.arrayValue, array.allSatisfy({ $0.stringValue != nil }) else {
                    return invalid("Param '\(param.name)' must be an array of strings")
                }
            default:
                break
            }
        }
        for param in descriptor.params where param.required {
            // files.download --waiting replaces paths entirely.
            if request.method == "files.download", param.name == "paths",
               request.params["waiting"]?.boolValue == true {
                continue
            }
            guard let value = request.params[param.name], value != .null else {
                return .failure(id: request.id, method: request.method, code: "invalid_params", message: "Missing required param '\(param.name)'", exitCode: 1)
            }
            if param.name == "paths" {
                let rawPaths = value.arrayValue?.compactMap(\.stringValue) ?? []
                guard !rawPaths.isEmpty else {
                    return .failure(id: request.id, method: request.method, code: "invalid_params", message: "Missing non-empty 'paths' array", exitCode: 1)
                }
                // Local existence only for files.upload; files.download
                // paths live on the phone and are checked there.
                if request.method == "files.upload" {
                    for path in rawPaths {
                        let expanded = (path as NSString).expandingTildeInPath
                        guard FileManager.default.fileExists(atPath: expanded) else {
                            return .failure(id: request.id, method: request.method, code: "file_not_found", message: "Path does not exist: \(expanded)", exitCode: 1)
                        }
                    }
                }
            }
        }
        if request.method == "setup" {
            let pair = request.params["pair"]?.stringValue
            let code = request.params["code"]?.stringValue
            if (pair == nil) != (code == nil) {
                return invalid("Params 'pair' and 'code' must be provided together")
            }
            if let pair, Endpoint(address: pair)?.isUsable != true {
                return invalid("Param 'pair' must be <ip>:<port>")
            }
            if let connect = request.params["connect"]?.stringValue, Endpoint(address: connect)?.isUsable != true {
                return invalid("Param 'connect' must be <ip>:<port>")
            }
        }
        if request.method.hasPrefix("files.") {
            if let failure = validatePhonePathParams(request) { return failure }
            if request.method == "files.find", let failure = filesFindQuery(request).failure { return failure }
            if request.method == "files.download", request.params["waiting"]?.boolValue == true,
               !(request.params["paths"]?.arrayValue ?? []).isEmpty {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Param 'waiting' takes no 'paths'", exitCode: 1, retryable: false)
            }
        }
        // Already-satisfied idempotent states stay valid with the link down:
        // adb.connect on a live transport, mount on a live mount.
        let bleExempt = (request.method == "adb.connect" && isAdbConnected && endpoint?.hasAdb == true)
            || (request.method == "mount" && isStorageServing)
        if descriptor.requiresBle, !bleExempt, !isGattConnected {
            return bleFailure(id: request.id, method: request.method)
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
        case "status", "doctor", "schema", "logs": return await executeControlQuery(request)
        case "adb.fetch_port", "adb.connect", "adb.disconnect": return await executeControlAdb(request)
        case "mount", "unmount": return await executeControlMount(request)
        case "sync.list", "sync.add", "sync.run", "sync.pause", "sync.resume", "sync.remove":
            return await executeControlSync(request)
        case "files.list", "files.find", "files.stat", "files.download", "files.upload": return await executeControlFiles(request)
        case "caffeinate.on", "stream", "stream.stop", "caffeinate.off": return await executeControlMedia(request)
        case "mirror": return executeControlMirror(request)
        case "setup": return await executeControlSetup(request)
        case "shizuku.setup": return await executeControlShizuku(request)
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

    @MainActor
    private func executeControlQuery(_ request: ControlRequest) async -> ControlResponse {
        switch request.method {
        case "status":
            return .success(id: request.id, method: request.method, result: buildStatusPayload())

        case "doctor":
            // Probe target for CLI `doctor`: same payload as status. The
            // CLI owns readiness (socket-file checks + reachability); this
            // method only proves the app answered with control enabled.
            return .success(id: request.id, method: request.method, result: buildStatusPayload())

        case "schema":
            return .success(id: request.id, method: request.method, result: [
                "schemaVersion": .string(ControlSocketConfig.schemaVersion),
                "commands": ControlCommandSchema.jsonArray(ControlCommandSchema.all)
            ])

        case "logs":
            let tail: Int
            var clamped = false
            if let rawTail = request.params["tail"] {
                guard let requested = rawTail.intValue else {
                    return .failure(id: request.id, method: request.method, code: "invalid_params",
                                    message: "Param 'tail' must be an integer", exitCode: 1, retryable: false)
                }
                guard requested >= 1 else {
                    return .failure(id: request.id, method: request.method, code: "invalid_params",
                                    message: "Param 'tail' must be >= 1", exitCode: 1, retryable: false)
                }
                clamped = requested > 200
                tail = min(200, requested)
            } else {
                tail = 40
            }
            let entries = PersistentLogStore.shared.loadRecentEntries(limit: tail)
            // UTC ISO8601 at the CLI boundary: locale/timezone-independent,
            // unlike the in-app log's local HH:mm:ss display time.
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            iso.timeZone = TimeZone(secondsFromGMT: 0)
            let lines = entries.map { JSONValue.string("[\(iso.string(from: $0.time))] \($0.text)") }
            return .success(id: request.id, method: request.method, result: [
                "count": .int(lines.count),
                "lines": .array(lines),
                "clamped": .bool(clamped)
            ])

        default:
            return .failure(id: request.id, method: request.method, code: "unknown_method", message: "Unknown method '\(request.method)'", exitCode: 1)
        }
    }

    @MainActor
    private func executeControlAdb(_ request: ControlRequest) async -> ControlResponse {
        switch request.method {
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

        default:
            return .failure(id: request.id, method: request.method, code: "unknown_method", message: "Unknown method '\(request.method)'", exitCode: 1)
        }
    }

    @MainActor
    private func executeControlMount(_ request: ControlRequest) async -> ControlResponse {
        switch request.method {
        case "mount":
            var headless = false
            if let headlessParam = request.params["headless"] {
                guard let value = headlessParam.boolValue else {
                    return .failure(id: request.id, method: request.method, code: "invalid_params",
                                    message: "Param 'headless' must be a boolean", exitCode: 1, retryable: false)
                }
                headless = value
            }
            // One retry: a mount right after an unmount can lose the race
            // against the phone file server restarting. On deadline timeout,
            // cancel so no orphan server/mount outlives the error.
            @MainActor
            func mountWithRetry(headless: Bool, isReady: () -> Bool) async -> Bool {
                for attempt in 0..<2 {
                    mountStorage(headless: headless)
                    let deadline = Date().addingTimeInterval(30)
                    while isStorageBusy && (headless || !isReady()) && Date() < deadline {
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                    if (!headless || !isStorageBusy), isReady() { return true }
                    if isStorageBusy {
                        unmountStorage()
                        break
                    }
                    guard attempt == 0 else { break }
                    try? await Task.sleep(for: .milliseconds(500))
                }
                return false
            }
            if headless {
                // Already serving (Finder mount, prior headless run, or one
                // still starting): hand back the live URL + who owns it.
                // Callers stop the server only when `alreadyServing:false`.
                func headlessResult(alreadyServing: Bool) -> ControlResponse {
                    guard let url = storageServer?.loopbackURL, let server = storageServer else {
                        return .failure(id: request.id, method: request.method, code: "mount_failed",
                                        message: storageError ?? errorText ?? "Headless storage server did not start",
                                        exitCode: 1)
                    }
                    let mode = isStorageMounted ? "finder" : (isStorageHeadless ? "headless" : "starting")
                    return .success(id: request.id, method: request.method, result: [
                        "mounted": .bool(isStorageMounted),
                        "headless": .bool(isStorageHeadless),
                        "alreadyMounted": .bool(alreadyServing),
                        "alreadyServing": .bool(alreadyServing),
                        "servingMode": .string(mode),
                        "url": .string(url),
                        "port": .int(Int(server.port))
                    ], next: ["rclone copy :webdav:<phone-dir> <local-dir> --config /dev/null --webdav-url '\(url)' --webdav-vendor other --transfers 4 --size-only --exclude '._*'"])
                }
                if storageServer?.loopbackURL != nil {
                    return headlessResult(alreadyServing: true)
                }
                guard isGattConnected else {
                    return bleFailure(id: request.id, method: request.method)
                }
                if await mountWithRetry(headless: true, isReady: { self.storageServer?.loopbackURL != nil }) {
                    return headlessResult(alreadyServing: false)
                }
                return .failure(
                    id: request.id,
                    method: request.method,
                    code: "mount_failed",
                    message: storageError ?? errorText ?? "Headless storage server did not start",
                    exitCode: 1
                )
            }
            if isStorageMounted, let mountPath = storageMountPath {
                return .success(id: request.id, method: request.method, result: [
                    "mounted": .bool(true),
                    "alreadyMounted": .bool(true),
                    "path": .string(mountPath)
                ], next: ["cp '\(mountPath)/<phone-path>' ~/Downloads/"])
            }
            guard isGattConnected else {
                return bleFailure(id: request.id, method: request.method)
            }
            // Headless -> Finder: settle 500ms so the phone file server
            // restart (stop above, start inside mount) does not lose its
            // race.
            let wasHeadless = isStorageHeadless
            if wasHeadless {
                unmountStorage()
                try? await Task.sleep(for: .milliseconds(500))
            }
            if await mountWithRetry(headless: false, isReady: { self.isStorageMounted && self.storageMountPath != nil }),
               let mountPath = storageMountPath {
                return .success(id: request.id, method: request.method, result: [
                    "mounted": .bool(true),
                    "alreadyMounted": .bool(false),
                    "path": .string(mountPath)
                ], next: ["cp '\(mountPath)/<phone-path>' ~/Downloads/"])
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

        default:
            return .failure(id: request.id, method: request.method, code: "unknown_method", message: "Unknown method '\(request.method)'", exitCode: 1)
        }
    }

    @MainActor
    private func executeControlFiles(_ request: ControlRequest) async -> ControlResponse {
        switch request.method {
        case "files.list":
            return await handleFilesList(request)

        case "files.find":
            return await handleFilesFind(request)

        case "files.stat":
            return await handleFilesStat(request)

        case "files.download":
            return await handleFilesDownload(request)

        case "files.upload":
            return await handleFilesUpload(request)

        default:
            return .failure(id: request.id, method: request.method, code: "unknown_method", message: "Unknown method '\(request.method)'", exitCode: 1)
        }
    }

    @MainActor
    private func executeControlMedia(_ request: ControlRequest) async -> ControlResponse {
        switch request.method {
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

        case "stream":
            let rawPath = request.params["path"]?.stringValue ?? ""
            if rawPath.hasPrefix("http://") || rawPath.hasPrefix("https://"),
               let url = URL(string: rawPath) {
                let pos = max(0, request.params["posSec"]?.intValue ?? 0)
                guard startWebLink(url: url, title: rawPath, posSec: pos, auto: false) else {
                    return .failure(id: request.id, method: request.method, code: "fs_unreachable",
                                    message: "Stream did not start (see AdbBle logs)", exitCode: 1, retryable: true)
                }
                return .success(id: request.id, method: request.method, result: [
                    "streaming": .bool(true), "name": .string(rawPath), "url": .string(url.absoluteString), "posSec": .int(pos)
                ], next: ["Tap the notification on the phone to play"])
            }
            let path = rawPath as NSString
            let expanded = path.expandingTildeInPath
            let ext = (expanded as NSString).pathExtension.lowercased()
            guard LocalMediaWatcher.videoExts.contains(ext) else {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Not a streamable video file (mkv/mp4/mov/webm/avi/m4v): \(expanded)", exitCode: 1, retryable: false)
            }
            guard FileManager.default.fileExists(atPath: expanded) else {
                return .failure(id: request.id, method: request.method, code: "file_not_found",
                                message: "Path does not exist: \(expanded)", exitCode: 1)
            }
            let pos = max(0, request.params["posSec"]?.intValue ?? 0)
            guard startStream(fileURL: URL(fileURLWithPath: expanded), posSec: pos, auto: false),
                  let url = streamServer?.urlString, let name = activeStreamName else {
                return .failure(id: request.id, method: request.method, code: "fs_unreachable",
                                message: "Stream did not start (see AdbBle logs)", exitCode: 1, retryable: true)
            }
            return .success(id: request.id, method: request.method, result: [
                "streaming": .bool(true), "name": .string(name), "url": .string(url), "posSec": .int(pos)
            ], next: ["Tap the notification on the phone to play"])

        case "stream.stop":
            stopStream(sendCancel: true)
            return .success(id: request.id, method: request.method, result: ["streaming": .bool(false)])

        case "caffeinate.off":
            stopCaffeinate(reason: "cli")
            return .success(id: request.id, method: request.method, result: [
                "active": .bool(false)
            ])

        default:
            return .failure(id: request.id, method: request.method, code: "unknown_method", message: "Unknown method '\(request.method)'", exitCode: 1)
        }
    }

    /// Open or close the native mirror window. The window lives in the app
    /// delegate; this only forwards. Opening with ADB down starts the ADB
    /// connect and the window appears once the transport lands.
    @MainActor
    private func executeControlMirror(_ request: ControlRequest) -> ControlResponse {
        guard let handler = mirrorWindowRequest else {
            return .failure(
                id: request.id, method: request.method, code: "window_unavailable",
                message: "Mirror window is not available in this build", exitCode: 1, retryable: false)
        }
        let open = request.params["open"]?.boolValue ?? true
        var targetPackage: String?
        if open, let app = request.params["app"]?.stringValue {
            guard MirrorTarget.isValidPackageName(app) else {
                return .failure(
                    id: request.id, method: request.method, code: "invalid_params",
                    message: "Invalid package name '\(app)'", exitCode: 1, retryable: false)
            }
            targetPackage = app
        }
        handler(MirrorWindowRequest(open: open, targetPackage: targetPackage))
        var result: [String: JSONValue] = [
            "open": .bool(open),
            "adbConnected": .bool(isAdbConnected)
        ]
        if let targetPackage { result["targetPackage"] = .string(targetPackage) }
        return .success(
            id: request.id, method: request.method,
            result: result,
            next: open
                ? ["Two-finger scroll over the mirror window scrolls the phone"]
                : ["adbble mirror"]
        )
    }

    /// Headless setup/update/reinstall of the Android app for agents. Delegates
    /// to `SetupCoordinator.runCLI` and returns its structured guidance.
    @MainActor
    private func executeControlSetup(_ request: ControlRequest) async -> ControlResponse {
        let intentRaw = request.params["intent"]?.stringValue ?? "add"
        guard let intent = SetupIntent(cliValue: intentRaw) else {
            return .failure(
                id: request.id, method: request.method, code: "invalid_params",
                message: "Param 'intent' must be add, update, or reinstall", exitCode: 1, retryable: false)
        }
        if intent == .reinstall, !request.confirm {
            return .failure(
                id: request.id, method: request.method, code: "confirmation_required",
                message: "'setup --intent reinstall' removes the phone app before reinstalling — retry with --yes to confirm",
                exitCode: 1, retryable: false,
                next: ["adbble --setup --intent reinstall --yes"])
        }
        let preferences = SetupCoordinator.PhonePreferences(
            suppressCopiedPopup: request.params["suppressCopiedPopup"]?.boolValue ?? false,
            notificationAccess: request.params["notificationAccess"]?.boolValue ?? true,
            batteryWhitelist: request.params["batteryWhitelist"]?.boolValue ?? true,
            pinQuickTile: request.params["pinQuickTile"]?.boolValue ?? true
        )
        let outcome = await setup.runCLI(
            intent: intent,
            serial: request.params["serial"]?.stringValue,
            pairAddress: request.params["pair"]?.stringValue,
            pairCode: request.params["code"]?.stringValue,
            connectAddress: request.params["connect"]?.stringValue,
            preferences: preferences,
            confirm: request.confirm,
            withShizuku: request.params["shizuku"]?.boolValue ?? false
        )
        if outcome.ok, let result = outcome.result, let object = controlObject(result) {
            return .success(id: request.id, method: request.method, result: object, next: outcome.next)
        }
        return .failure(
            id: request.id, method: request.method,
            code: outcome.code ?? "setup_failed",
            message: outcome.message,
            exitCode: 1, retryable: false,
            next: outcome.next)
    }

    /// Install and start the recommended Shizuku fork over ADB.
    @MainActor
    private func executeControlShizuku(_ request: ControlRequest) async -> ControlResponse {
        let outcome = await setup.runShizukuSetup(serial: request.params["serial"]?.stringValue)
        if outcome.ok, let result = outcome.result, let object = controlObject(result) {
            return .success(id: request.id, method: request.method, result: object, next: outcome.next)
        }
        return .failure(
            id: request.id, method: request.method,
            code: outcome.code ?? "shizuku_failed",
            message: outcome.message,
            exitCode: 1, retryable: false,
            next: outcome.next)
    }

    private func controlObject<T: Encodable>(_ value: T) -> [String: JSONValue]? {
        guard let data = try? JSONEncoder().encode(value),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return decoded.objectValue
    }

    // MARK: - Helpers

    /// The one transfer snapshot shape (status, share starts, --wait settle).
    func transferSnapshot(_ transfer: TransferState) -> [String: JSONValue] {
        let phaseName: String
        var phaseError: String?
        switch transfer.phase {
        case .progress: phaseName = "progress"
        case .installing: phaseName = "installing"
        case .awaitingAcceptance: phaseName = "awaitingAcceptance"
        case .succeeded: phaseName = "succeeded"
        case .failed(let message):
            phaseName = "failed"
            phaseError = message
        }
        var snapshot: [String: JSONValue] = [
            "id": .string(transfer.id.uuidString),
            "phase": .string(phaseName),
            "direction": .string(transfer.direction == .incoming ? "incoming" : "outgoing"),
            "displayName": .string(transfer.displayName),
            "isFolder": .bool(transfer.isFolder),
            "itemCount": .int(transfer.itemCount),
            "totalBytes": .int(Int(transfer.totalBytes)),
            "completedBytes": .int(Int(transfer.completedBytes)),
            "fraction": .double(transfer.fraction)
        ]
        if let phaseError { snapshot["error"] = .string(phaseError) }
        if let savedURL = transfer.savedURL { snapshot["savedPath"] = .string(savedURL.path) }
        return snapshot
    }

    /// Server-side `--wait` settle loop for files.upload / download --waiting. Only the
    /// transfer created after `baselineId` counts — a stale pill state from
    /// an earlier transfer (failed states persist) can never latch this
    /// wait. `allowNoTransfer` (download only): no candidate within the
    /// grace window means zero shares were waiting, a successful no-op.
    @MainActor
    func awaitShareSettled(
        id: String,
        method: String,
        baselineId: UUID?,
        startedResult: [String: JSONValue],
        allowNoTransfer: Bool
    ) async -> ControlResponse {
        let deadline = Date().addingTimeInterval(1800)
        let waitStarted = Date()
        while Date() < deadline {
            if let current = transfer, current.id != baselineId {
                switch current.phase {
                case .succeeded:
                    var result = startedResult
                    result["transfer"] = .object(transferSnapshot(current))
                    result["completed"] = .bool(true)
                    return .success(
                        id: id, method: method, result: result,
                        next: current.savedURL.map { ["open '\($0.path)'"] }
                    )
                case .failed(let message):
                    return .failure(
                        id: id, method: method, code: "transfer_failed",
                        message: message.isEmpty ? "Transfer failed" : message,
                        exitCode: 1, retryable: false
                    )
                case .progress, .installing, .awaitingAcceptance:
                    break
                }
            } else if Date().timeIntervalSince(waitStarted) > 15 {
                if allowNoTransfer {
                    var result = startedResult
                    result["completed"] = .bool(true)
                    return .success(id: id, method: method, result: result)
                }
                if transfer?.id == baselineId || transfer == nil {
                    return .failure(
                        id: id, method: method, code: "transfer_failed",
                        message: "Transfer never started (see the pill / 'adbble logs')",
                        exitCode: 1, retryable: false
                    )
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return .failure(
            id: id, method: method, code: "transfer_timeout",
            message: "Transfer still running after 1800s; poll 'adbble status' for transfer.phase",
            exitCode: 1, retryable: true
        )
    }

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
        // Phone screen/foreground state (CB07 telemetry): omitted while
        // unknown, like batteryPercent. foregroundApp is the last-resumed
        // package — not visible while screenOn is false.
        if phoneScreenStateKnown {
            result["screenOn"] = .bool(isPhoneScreenOn)
        }
        if let phoneForegroundApp {
            result["foregroundApp"] = .string(phoneForegroundApp)
        }
        if let phonePreviousApp {
            result["previousApp"] = .string(phonePreviousApp)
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
        if isStorageHeadless {
            result["storageHeadless"] = .bool(true)
        }
        if let webdavUrl = storageServer?.loopbackURL {
            result["webdavUrl"] = .string(webdavUrl)
        }
        if let macMediaState, !macMediaState.track.isEmpty {
            result["macMedia"] = .string(macMediaState.track)
        }
        if let activeStreamName {
            result["streamName"] = .string(activeStreamName)
            result["streaming"] = .bool(true)
        }
        if let errorText {
            result["lastError"] = .string(errorText)
        }
        if let transfer {
            // Live transfer snapshot so agents can poll share completion
            // instead of scraping logs. Absent when no transfer has run.
            result["transfer"] = .object(transferSnapshot(transfer))
        }
        return result
    }

    @MainActor
    private func handleAdbFetchPort(id: String, method: String) async -> ControlResponse {
        guard isGattConnected else {
            return bleFailure(id: id, method: method)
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
            ], next: ["adbble adb connect", "adb connect \(resolved.address)"])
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
            ], next: ["adb -s \(endpoint.address) shell <command>"])
        }
        guard isGattConnected else {
            return bleFailure(id: id, method: method)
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
            ], next: ["adb -s \(active.address) shell <command>"])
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
                return bleFailure(id: id, method: method)
            case .busy:
                return .failure(id: id, method: method, code: "adb_busy", message: onDemand.localizedDescription, exitCode: 1, retryable: true)
            default:
                return .failure(id: id, method: method, code: fallbackCode, message: onDemand.localizedDescription, exitCode: 1)
            }
        }
        if !isGattConnected {
            return bleFailure(id: id, method: method)
        }
        return .failure(id: id, method: method, code: fallbackCode, message: error.localizedDescription, exitCode: 1)
    }
}
