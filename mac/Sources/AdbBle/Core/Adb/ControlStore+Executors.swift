import AdbBleControl
import Foundation

extension ControlStore {
    @MainActor
    func executeControlFiles(_ request: ControlRequest) async -> ControlResponse {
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
    func executeControlMedia(_ request: ControlRequest) async -> ControlResponse {
        switch request.method {
        case "caffeinate.on":
            let requestedTTL = request.params["ttl"]?.intValue
            switch caffeinate.start(requestedTTL: requestedTTL) {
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
                guard stream.startWebLink(url: url, title: rawPath, posSec: pos, auto: false) else {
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
            guard stream.startStream(fileURL: URL(fileURLWithPath: expanded), posSec: pos, auto: false),
                  let url = stream.streamServer?.urlString, let name = stream.activeStreamName else {
                return .failure(id: request.id, method: request.method, code: "fs_unreachable",
                                message: "Stream did not start (see AdbBle logs)", exitCode: 1, retryable: true)
            }
            return .success(id: request.id, method: request.method, result: [
                "streaming": .bool(true), "name": .string(name), "url": .string(url), "posSec": .int(pos)
            ], next: ["Tap the notification on the phone to play"])

        case "stream.stop":
            stream.stopStream(sendCancel: true)
            return .success(id: request.id, method: request.method, result: ["streaming": .bool(false)])

        case "caffeinate.off":
            caffeinate.stop(reason: "cli")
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
    func executeControlMirror(_ request: ControlRequest) -> ControlResponse {
        guard let handler = device.mirrorWindowRequest else {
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
            "adbConnected": .bool(device.isAdbConnected)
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
    func executeControlSetup(_ request: ControlRequest) async -> ControlResponse {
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
    func executeControlShizuku(_ request: ControlRequest) async -> ControlResponse {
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

    func controlObject<T: Encodable>(_ value: T) -> [String: JSONValue]? {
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
            if let current = transferStore.transfer, current.id != baselineId {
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
                if transferStore.transfer?.id == baselineId || transferStore.transfer == nil {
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
}
