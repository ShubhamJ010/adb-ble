import AdbBleControl
import Foundation

extension ControlStore {
    @MainActor
    func validateControlRequest(
        _ request: ControlRequest,
        descriptor: ControlCommandDescriptor?
    ) -> ControlResponse? {
        guard let descriptor else {
            return .failure(id: request.id, method: request.method, code: "unknown_method", message: "Unknown method '\(request.method)'", exitCode: 1)
        }
        if let failure = validateControlParams(request, descriptor: descriptor) { return failure }
        if let failure = validateRequiredControlParams(request, descriptor: descriptor) { return failure }
        if let failure = validateDomainControlParams(request) { return failure }
        // Already-satisfied idempotent states stay valid with the link down:
        // adb.connect on a live transport, mount on a live mount.
        let bleExempt = (request.method == "adb.connect" && device.isAdbConnected && endpoint?.hasAdb == true)
            || (request.method == "mount" && storage.isStorageServing)
        if descriptor.requiresBle, !bleExempt, !link.isGattConnected {
            return bleFailure(id: request.id, method: request.method)
        }
        if request.method == "caffeinate.on", screenLockedProvider() {
            return .failure(id: request.id, method: request.method, code: "screen_locked", message: "Mac screen is locked; unlock before keeping display awake", exitCode: 1)
        }
        return nil
    }

    private func validateControlParams(
        _ request: ControlRequest,
        descriptor: ControlCommandDescriptor
    ) -> ControlResponse? {
        func invalid(_ message: String) -> ControlResponse {
            .failure(id: request.id, method: request.method, code: "invalid_params", message: message, exitCode: 1)
        }
        let knownParams = Set(descriptor.params.map(\.name))
        for key in request.params.keys.sorted() where !knownParams.contains(key) {
            return invalid("Unknown param '\(key)' for '\(request.method)'")
        }
        for param in descriptor.params {
            guard let value = request.params[param.name], value != .null else { continue }
            if let message = validateParamType(param, value: value) {
                return invalid(message)
            }
        }
        return nil
    }

    private func validateParamType(_ param: ControlCommandParam, value: JSONValue) -> String? {
        switch param.type {
        case "int":
            guard let n = value.intValue else { return "Param '\(param.name)' must be an integer" }
            if let minValue = param.minValue, n < minValue { return "Param '\(param.name)' must be >= \(minValue)" }
            if param.clamps != true, let maxValue = param.maxValue, n > maxValue { return "Param '\(param.name)' must be <= \(maxValue)" }
        case "string":
            guard let s = value.stringValue else { return "Param '\(param.name)' must be a string" }
            if let enumValues = param.enumValues, !enumValues.contains(s) {
                return "Param '\(param.name)' must be \(enumValues.joined(separator: ", "))"
            }
        case "bool":
            if value.boolValue == nil { return "Param '\(param.name)' must be a boolean" }
        case "[string]":
            guard let array = value.arrayValue, array.allSatisfy({ $0.stringValue != nil }) else {
                return "Param '\(param.name)' must be an array of strings"
            }
        default:
            break
        }
        return nil
    }

    private func validateRequiredControlParams(
        _ request: ControlRequest,
        descriptor: ControlCommandDescriptor
    ) -> ControlResponse? {
        for param in descriptor.params where param.required {
            // files.download --waiting replaces paths entirely.
            if request.method == "files.download", param.name == "paths",
               request.params["waiting"]?.boolValue == true {
                continue
            }
            guard let value = request.params[param.name], value != .null else {
                return .failure(id: request.id, method: request.method, code: "invalid_params", message: "Missing required param '\(param.name)'", exitCode: 1)
            }
            if param.name == "paths", let failure = validatePathsParam(request, value: value) {
                return failure
            }
        }
        return nil
    }

    private func validatePathsParam(_ request: ControlRequest, value: JSONValue) -> ControlResponse? {
        let rawPaths = value.arrayValue?.compactMap(\.stringValue) ?? []
        guard !rawPaths.isEmpty else {
            return .failure(id: request.id, method: request.method, code: "invalid_params", message: "Missing non-empty 'paths' array", exitCode: 1)
        }
        // Local existence only for files.upload; files.download paths live on the phone.
        if request.method == "files.upload" {
            for path in rawPaths {
                let expanded = (path as NSString).expandingTildeInPath
                guard FileManager.default.fileExists(atPath: expanded) else {
                    return .failure(id: request.id, method: request.method, code: "file_not_found", message: "Path does not exist: \(expanded)", exitCode: 1)
                }
            }
        }
        return nil
    }

    private func validateDomainControlParams(_ request: ControlRequest) -> ControlResponse? {
        func invalid(_ message: String) -> ControlResponse {
            .failure(id: request.id, method: request.method, code: "invalid_params", message: message, exitCode: 1)
        }
        if request.method == "setup" {
            let pair = request.params["pair"]?.stringValue
            let code = request.params["code"]?.stringValue
            if (pair == nil) != (code == nil) { return invalid("Params 'pair' and 'code' must be provided together") }
            if let pair, Endpoint(address: pair)?.isUsable != true { return invalid("Param 'pair' must be <ip>:<port>") }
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
        return nil
    }

    @MainActor
    func executeControlRequest(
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
        case "event.schema", "event.config.get", "event.config.set", "event.token", "event.snippet",
             "event.emit", "event.test", "event.sub", "event.unsub", "event.ls", "event.watch":
            return await executeControlEvent(request)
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
    func executeControlQuery(_ request: ControlRequest) async -> ControlResponse {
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
    func executeControlAdb(_ request: ControlRequest) async -> ControlResponse {
        switch request.method {
        case "adb.fetch_port":
            return await handleAdbFetchPort(id: request.id, method: request.method)

        case "adb.connect":
            return await handleAdbConnect(id: request.id, method: request.method)

        case "adb.disconnect":
            // Same path as the UI Disconnect button (flags + close sequence).
            device.adbDisconnect()
            return .success(id: request.id, method: request.method, result: [
                "disconnected": .bool(true),
                "adbState": .string("idle")
            ])

        default:
            return .failure(id: request.id, method: request.method, code: "unknown_method", message: "Unknown method '\(request.method)'", exitCode: 1)
        }
    }

    @MainActor
    func executeControlMount(_ request: ControlRequest) async -> ControlResponse {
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
            return headless
                ? await executeHeadlessMount(request)
                : await executeFinderMount(request)
        case "unmount":
            storage.unmountStorage()
            return .success(id: request.id, method: request.method, result: ["mounted": .bool(false)])
        default:
            return .failure(id: request.id, method: request.method, code: "unknown_method", message: "Unknown method '\(request.method)'", exitCode: 1)
        }
    }

    @MainActor
    private func mountWithRetry(headless: Bool, isReady: () -> Bool) async -> Bool {
        // One retry: a mount right after an unmount can lose the race
        // against the phone file server restarting. On deadline timeout,
        // cancel so no orphan server/mount outlives the error.
        for attempt in 0..<2 {
            storage.mountStorage(headless: headless)
            let deadline = Date().addingTimeInterval(30)
            while storage.isStorageBusy && (headless || !isReady()) && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(250))
            }
            if (!headless || !storage.isStorageBusy), isReady() { return true }
            if storage.isStorageBusy { storage.unmountStorage(); break }
            guard attempt == 0 else { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    @MainActor
    private func executeHeadlessMount(_ request: ControlRequest) async -> ControlResponse {
        if storage.storageServer?.loopbackURL != nil { return headlessMountResult(request, alreadyServing: true) }
        guard link.isGattConnected else { return bleFailure(id: request.id, method: request.method) }
        if await mountWithRetry(headless: true, isReady: { self.storage.storageServer?.loopbackURL != nil }) {
            return headlessMountResult(request, alreadyServing: false)
        }
        return .failure(
            id: request.id, method: request.method, code: "mount_failed",
            message: storage.storageError ?? device.errorText ?? "Headless storage server did not start", exitCode: 1
        )
    }

    @MainActor
    private func headlessMountResult(_ request: ControlRequest, alreadyServing: Bool) -> ControlResponse {
        guard let url = storage.storageServer?.loopbackURL, let server = storage.storageServer else {
            return .failure(
                id: request.id, method: request.method, code: "mount_failed",
                message: storage.storageError ?? device.errorText ?? "Headless storage server did not start", exitCode: 1
            )
        }
        let mode = storage.isStorageMounted ? "finder" : (storage.isStorageHeadless ? "headless" : "starting")
        return .success(id: request.id, method: request.method, result: [
            "mounted": .bool(storage.isStorageMounted),
            "headless": .bool(storage.isStorageHeadless),
            "alreadyMounted": .bool(alreadyServing),
            "alreadyServing": .bool(alreadyServing),
            "servingMode": .string(mode),
            "url": .string(url),
            "port": .int(Int(server.port))
        ], next: ["rclone copy :webdav:<phone-dir> <local-dir> --config /dev/null --webdav-url '\(url)' --webdav-vendor other --transfers 4 --size-only --exclude '._*'"])
    }

    @MainActor
    private func executeFinderMount(_ request: ControlRequest) async -> ControlResponse {
        if storage.isStorageMounted, let mountPath = storage.storageMountPath {
            return .success(id: request.id, method: request.method, result: [
                "mounted": .bool(true), "alreadyMounted": .bool(true), "path": .string(mountPath)
            ], next: ["cp '\(mountPath)/<phone-path>' ~/Downloads/"])
        }
        guard link.isGattConnected else { return bleFailure(id: request.id, method: request.method) }
        // Headless -> Finder: settle 500ms so the phone file server restart does not lose its race.
        if storage.isStorageHeadless {
            storage.unmountStorage()
            try? await Task.sleep(for: .milliseconds(500))
        }
        if await mountWithRetry(headless: false, isReady: { self.storage.isStorageMounted && self.storage.storageMountPath != nil }),
           let mountPath = storage.storageMountPath {
            return .success(id: request.id, method: request.method, result: [
                "mounted": .bool(true), "alreadyMounted": .bool(false), "path": .string(mountPath)
            ], next: ["cp '\(mountPath)/<phone-path>' ~/Downloads/"])
        }
        return .failure(
            id: request.id, method: request.method, code: "mount_failed",
            message: storage.storageError ?? device.errorText ?? "Storage mount did not complete", exitCode: 1
        )
    }
}
