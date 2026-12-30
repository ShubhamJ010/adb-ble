import AdbBleControl
import Foundation

extension ControlStore {
    @MainActor
    func executeControlSync(_ request: ControlRequest) async -> ControlResponse {
        switch request.method {
        case "sync.list": return executeControlSyncList(request)
        case "sync.add": return await executeControlSyncAdd(request)
        case "sync.run": return await executeControlSyncRun(request)
        case "sync.pause", "sync.resume": return executeControlSyncPauseResume(request)
        case "sync.remove": return executeControlSyncRemove(request)
        default:
            return .failure(id: request.id, method: request.method, code: "unknown_method",
                            message: "Unknown method '\(request.method)'", exitCode: 1)
        }
    }

    @MainActor
    private func executeControlSyncList(_ request: ControlRequest) -> ControlResponse {
        let rules = folderSyncSession.folderSyncRules.map { ruleToJSON($0) }
        return .success(id: request.id, method: request.method, result: [
            "count": .int(rules.count),
            "activeId": folderSyncSession.activeFolderSyncId.map { .string($0) } ?? .null,
            "registryPath": .string(FolderSyncStore.fileURL.path),
            "rules": .array(rules)
        ], next: rules.isEmpty ? ["adbble sync add <mac-path> <phone-path> --mode bisync --every 3h"] : nil)
    }

    private struct SyncAddParams {
        let id: String
        let macPath: String
        let rawPhone: String
        let mode: FolderSyncRule.Mode
        let intervalMinutes: Int
        let readOnly: Bool
        let applyVisuals: Bool
        let dryRun: Bool
    }

    private struct SyncValidationError: Error { let response: ControlResponse }

    @MainActor
    private func validateSyncAddParams(_ request: ControlRequest) -> Result<SyncAddParams, SyncValidationError> {
        func fail(_ code: String, _ message: String) -> Result<SyncAddParams, SyncValidationError> {
            .failure(SyncValidationError(response: .failure(
                id: request.id, method: request.method, code: code,
                message: message, exitCode: 1, retryable: false
            )))
        }
        guard let rawMac = request.params["macPath"]?.stringValue, !rawMac.isEmpty else {
            return fail("invalid_params", "Param 'macPath' is required")
        }
        let macPath = (rawMac as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: macPath, isDirectory: &isDir), isDir.boolValue else {
            return fail("invalid_path", "Mac folder does not exist: \(macPath)")
        }
        let rawPhone = request.params["phonePath"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawPhone.isEmpty, !rawPhone.split(separator: "/").contains("..") else {
            return fail("invalid_params", "Param 'phonePath' must be a non-empty path without '..'")
        }
        let modeRaw = request.params["mode"]?.stringValue ?? FolderSyncRule.Mode.bisync.rawValue
        guard let mode = FolderSyncRule.Mode(rawValue: modeRaw) else {
            return fail("invalid_params", "Param 'mode' must be 'copy', 'pull', or 'bisync'")
        }
        let intervalRaw = request.params["every"]?.stringValue ?? "3h"
        guard let intervalMinutes = FolderSyncRule.parseInterval(intervalRaw) else {
            return fail("invalid_params", "Param 'every' must be like '3d', '3h', '30m', or '0'")
        }
        let readOnly = request.params["readOnly"]?.boolValue ?? false
        if readOnly && mode == .pull {
            return fail("invalid_params", "readOnly cannot be combined with mode 'pull' (pull writes to Mac)")
        }
        let id: String
        if let explicitName = request.params["name"]?.stringValue, !explicitName.isEmpty {
            id = FolderSyncRule.slug(from: explicitName)
        } else {
            id = FolderSyncRule.uniqueSlug(from: macPath, existingIds: Set(folderSyncSession.folderSyncRules.map(\.id)))
        }
        return .success(SyncAddParams(
            id: id, macPath: macPath, rawPhone: rawPhone, mode: mode,
            intervalMinutes: intervalMinutes, readOnly: readOnly,
            applyVisuals: request.params["visuals"]?.boolValue ?? true,
            dryRun: request.dryRun || (request.params["dryRun"]?.boolValue ?? false)
        ))
    }

    @MainActor
    private func executeControlSyncAdd(_ request: ControlRequest) async -> ControlResponse {
        let params: SyncAddParams
        switch validateSyncAddParams(request) {
        case .success(let value): params = value
        case .failure(let error): return error.response
        }

        // Canonicalize phone path casing when BLE is live so WebDAV/rclone match verbatim.
        var phonePath = FolderSyncRule.normalizedPhonePath(params.rawPhone)
        if link.isGattConnected, let fs = try? await transferStore.fsClient() {
            phonePath = (await PhoneFs.canonicalPhonePath(fs: fs, path: phonePath)).path
        }

        let macPath = params.macPath
        let (evicted, stats) = await Task.detached(priority: .utility) {
            (FolderSyncVisuals.countEvictedCloudFiles(at: macPath), FolderSyncVisuals.countLocalFiles(at: macPath))
        }.value
        var warnings: [String] = []
        if evicted > 0 {
            warnings.append("\(evicted) iCloud file(s) are not downloaded locally — download them before syncing.")
        }
        if macPath.contains("Mobile Documents/com~apple~CloudDocs") && evicted == 0 {
            warnings.append("Folder is in iCloud Drive; keep it downloaded locally.")
        }

        if params.dryRun {
            return .success(id: request.id, method: request.method, result: [
                "dryRun": .bool(true), "id": .string(params.id), "macPath": .string(macPath),
                "phonePath": .string(phonePath), "mode": .string(params.mode.rawValue),
                "interval": .string(FolderSyncRule.formatInterval(params.intervalMinutes)),
                "readOnly": .bool(params.readOnly), "localFiles": .int(stats.count),
                "localBytes": .int(Int(stats.bytes)), "evictedCloudFiles": .int(evicted),
                "warnings": .array(warnings.map { .string($0) })
            ])
        }

        let existing = folderSyncSession.folderSyncRules.first { $0.id == params.id }
        let rule = FolderSyncRule(
            id: params.id, macPath: macPath, phonePath: phonePath, mode: params.mode,
            intervalMinutes: params.intervalMinutes, paused: existing?.paused ?? false,
            readOnly: params.readOnly, applyVisuals: params.applyVisuals,
            lastRunAt: existing?.lastRunAt,
            lastStatus: link.isGattConnected ? (existing?.lastStatus ?? .upToDate) : .waitingPhone,
            lastDetail: existing?.lastDetail ?? (link.isGattConnected ? "Ready" : "Waiting for phone"),
            lastFileCount: stats.count, lastBytes: stats.bytes
        )
        folderSyncSession.updateFolderSyncRule(rule)
        return .success(id: request.id, method: request.method, result: [
            "rule": ruleToJSON(rule), "warnings": .array(warnings.map { .string($0) }),
            "evictedCloudFiles": .int(evicted)
        ], next: [
            "adbble sync run \(rule.id) --dry-run",
            rule.mode == .bisync ? "adbble sync run \(rule.id) --resync" : "adbble sync run \(rule.id)"
        ])
    }

    @MainActor
    private func executeControlSyncRun(_ request: ControlRequest) async -> ControlResponse {
        guard let id = request.params["name"]?.stringValue, !id.isEmpty else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Param 'name' is required", exitCode: 1, retryable: false)
        }
        let dryRun = request.dryRun || (request.params["dryRun"]?.boolValue ?? false)
        let resync = request.params["resync"]?.boolValue ?? false
        let outcome = await folderSyncSession.runFolderSync(id: id, dryRun: dryRun, resync: resync, reason: "cli")
        var payload: [String: JSONValue] = [
            "id": .string(id), "ok": .bool(outcome.ok), "dryRun": .bool(dryRun),
            "status": .string(outcome.status.rawValue), "detail": .string(outcome.detail)
        ]
        if !outcome.output.isEmpty {
            payload["output"] = .string(outcome.output.split(separator: "\n").suffix(40).joined(separator: "\n"))
        }
        if let rule = outcome.rule { payload["rule"] = ruleToJSON(rule) }
        if outcome.ok { return .success(id: request.id, method: request.method, result: payload) }
        return .failure(
            id: request.id, method: request.method,
            code: outcome.status == .waitingPhone ? "ble_disconnected" : "sync_failed",
            message: outcome.detail,
            exitCode: outcome.status == .waitingPhone ? 3 : 1,
            retryable: outcome.retryable
        )
    }

    @MainActor
    private func executeControlSyncPauseResume(_ request: ControlRequest) -> ControlResponse {
        guard let id = request.params["name"]?.stringValue, !id.isEmpty else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Param 'name' is required", exitCode: 1, retryable: false)
        }
        guard let rule = folderSyncSession.setFolderSyncPaused(id: id, paused: request.method == "sync.pause") else {
            return .failure(id: request.id, method: request.method, code: "not_found",
                            message: "Sync rule '\(id)' not found", exitCode: 1, retryable: false)
        }
        return .success(id: request.id, method: request.method, result: ["rule": ruleToJSON(rule)])
    }

    @MainActor
    private func executeControlSyncRemove(_ request: ControlRequest) -> ControlResponse {
        guard let id = request.params["name"]?.stringValue, !id.isEmpty else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Param 'name' is required", exitCode: 1, retryable: false)
        }
        let keepTag = request.params["keepTag"]?.boolValue ?? false
        guard let removed = folderSyncSession.removeFolderSyncRule(id: id, keepTag: keepTag) else {
            return .failure(id: request.id, method: request.method, code: "not_found",
                            message: "Sync rule '\(id)' not found", exitCode: 1, retryable: false)
        }
        return .success(id: request.id, method: request.method, result: [
            "removed": .string(removed.id), "macPath": .string(removed.macPath), "filesDeleted": .bool(false)
        ])
    }

    private func ruleToJSON(_ rule: FolderSyncRule) -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(rule.id),
            "name": .string(rule.displayName),
            "macPath": .string(rule.macPath),
            "phonePath": .string(rule.phonePath),
            "mode": .string(rule.mode.rawValue),
            "intervalMinutes": .int(rule.intervalMinutes),
            "interval": .string(FolderSyncRule.formatInterval(rule.intervalMinutes)),
            "paused": .bool(rule.paused),
            "readOnly": .bool(rule.readOnly),
            "applyVisuals": .bool(rule.applyVisuals),
            "status": .string(folderSyncSession.activeFolderSyncId == rule.id ? FolderSyncRule.Status.syncing.rawValue : rule.lastStatus.rawValue)
        ]
        let iso = ISO8601DateFormatter()
        if let lastRunAt = rule.lastRunAt { obj["lastRunAt"] = .string(iso.string(from: lastRunAt)) }
        if let nextRunAt = rule.nextRunAt { obj["nextRunAt"] = .string(iso.string(from: nextRunAt)) }
        if let detail = rule.lastDetail { obj["lastDetail"] = .string(detail) }
        if let count = rule.lastFileCount { obj["lastFileCount"] = .int(count) }
        if let bytes = rule.lastBytes { obj["lastBytes"] = .int(Int(bytes)) }
        return .object(obj)
    }
}
