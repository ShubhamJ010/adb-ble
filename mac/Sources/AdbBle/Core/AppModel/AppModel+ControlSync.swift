import AdbBleControl
import Foundation

extension AppModel {
    @MainActor
    func executeControlSync(_ request: ControlRequest) async -> ControlResponse {
        switch request.method {
        case "sync.list":
            let rules = folderSyncRules.map { ruleToJSON($0) }
            return .success(id: request.id, method: request.method, result: [
                "count": .int(rules.count),
                "activeId": activeFolderSyncId.map { .string($0) } ?? .null,
                "registryPath": .string(FolderSyncStore.fileURL.path),
                "rules": .array(rules)
            ], next: rules.isEmpty ? ["adbble sync add <mac-path> <phone-path> --mode bisync --every 3h --on-connect"] : nil)

        case "sync.add":
            guard let rawMac = request.params["macPath"]?.stringValue, !rawMac.isEmpty else {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Param 'macPath' is required", exitCode: 1, retryable: false)
            }
            let macPath = (rawMac as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: macPath, isDirectory: &isDir), isDir.boolValue else {
                return .failure(id: request.id, method: request.method, code: "invalid_path",
                                message: "Mac folder does not exist: \(macPath)", exitCode: 1, retryable: false)
            }
            let rawPhone = request.params["phonePath"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawPhone.isEmpty,
                  !rawPhone.split(separator: "/").contains("..") else {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Param 'phonePath' must be a non-empty path without '..'", exitCode: 1, retryable: false)
            }
            let modeRaw = request.params["mode"]?.stringValue ?? FolderSyncRule.Mode.bisync.rawValue
            guard let mode = FolderSyncRule.Mode(rawValue: modeRaw) else {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Param 'mode' must be 'copy', 'pull', or 'bisync'", exitCode: 1, retryable: false)
            }
            let intervalRaw = request.params["every"]?.stringValue ?? "3h"
            guard let intervalMinutes = FolderSyncRule.parseInterval(intervalRaw) else {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Param 'every' must be like '3d', '3h', '30m', or '0'", exitCode: 1, retryable: false)
            }
            let onConnect = request.params["onConnect"]?.boolValue ?? true
            let readOnly = request.params["readOnly"]?.boolValue ?? false
            if readOnly && mode == .pull {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "readOnly cannot be combined with mode 'pull' (pull writes to Mac)",
                                exitCode: 1, retryable: false)
            }
            let applyVisuals = request.params["visuals"]?.boolValue ?? true
            let dryRun = request.dryRun || (request.params["dryRun"]?.boolValue ?? false)
            let id: String
            if let explicitName = request.params["name"]?.stringValue, !explicitName.isEmpty {
                id = FolderSyncRule.slug(from: explicitName)
            } else {
                id = FolderSyncRule.uniqueSlug(
                    from: macPath,
                    existingIds: Set(folderSyncRules.map(\.id))
                )
            }

            // Canonicalize phone path casing when BLE is live so WebDAV/rclone match verbatim.
            var phonePath = FolderSyncRule.normalizedPhonePath(rawPhone)
            if isGattConnected, let fs = try? await fsClient() {
                phonePath = (await Self.canonicalPhonePath(fs: fs, path: phonePath)).path
            }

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

            if dryRun {
                return .success(id: request.id, method: request.method, result: [
                    "dryRun": .bool(true),
                    "id": .string(id),
                    "macPath": .string(macPath),
                    "phonePath": .string(phonePath),
                    "mode": .string(mode.rawValue),
                    "interval": .string(FolderSyncRule.formatInterval(intervalMinutes)),
                    "onConnect": .bool(onConnect),
                    "readOnly": .bool(readOnly),
                    "localFiles": .int(stats.count),
                    "localBytes": .int(Int(stats.bytes)),
                    "evictedCloudFiles": .int(evicted),
                    "warnings": .array(warnings.map { .string($0) })
                ])
            }

            let existing = folderSyncRules.first { $0.id == id }
            let rule = FolderSyncRule(
                id: id,
                macPath: macPath,
                phonePath: phonePath,
                mode: mode,
                intervalMinutes: intervalMinutes,
                onConnect: onConnect,
                paused: existing?.paused ?? false,
                readOnly: readOnly,
                applyVisuals: applyVisuals,
                lastRunAt: existing?.lastRunAt,
                lastStatus: isGattConnected ? (existing?.lastStatus ?? .upToDate) : .waitingPhone,
                lastDetail: existing?.lastDetail ?? (isGattConnected ? "Ready" : "Waiting for phone"),
                lastFileCount: stats.count,
                lastBytes: stats.bytes
            )
            updateFolderSyncRule(rule)
            return .success(id: request.id, method: request.method, result: [
                "rule": ruleToJSON(rule),
                "warnings": .array(warnings.map { .string($0) }),
                "evictedCloudFiles": .int(evicted)
            ], next: [
                "adbble sync run \(rule.id) --dry-run",
                rule.mode == .bisync ? "adbble sync run \(rule.id) --resync" : "adbble sync run \(rule.id)"
            ])

        case "sync.run":
            guard let id = request.params["name"]?.stringValue, !id.isEmpty else {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Param 'name' is required", exitCode: 1, retryable: false)
            }
            let dryRun = request.dryRun || (request.params["dryRun"]?.boolValue ?? false)
            let resync = request.params["resync"]?.boolValue ?? false
            let outcome = await runFolderSync(id: id, dryRun: dryRun, resync: resync, reason: "cli")
            var payload: [String: JSONValue] = [
                "id": .string(id),
                "ok": .bool(outcome.ok),
                "dryRun": .bool(dryRun),
                "status": .string(outcome.status.rawValue),
                "detail": .string(outcome.detail)
            ]
            if !outcome.output.isEmpty {
                let tail = outcome.output.split(separator: "\n").suffix(40).joined(separator: "\n")
                payload["output"] = .string(tail)
            }
            if let rule = outcome.rule { payload["rule"] = ruleToJSON(rule) }
            if outcome.ok {
                return .success(id: request.id, method: request.method, result: payload)
            }
            return .failure(
                id: request.id,
                method: request.method,
                code: outcome.status == .waitingPhone ? "ble_disconnected" : "sync_failed",
                message: outcome.detail,
                exitCode: outcome.status == .waitingPhone ? 3 : 1,
                retryable: outcome.status == .waitingPhone || outcome.status == .error
            )

        case "sync.pause", "sync.resume":
            guard let id = request.params["name"]?.stringValue, !id.isEmpty else {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Param 'name' is required", exitCode: 1, retryable: false)
            }
            let pause = request.method == "sync.pause"
            guard let rule = setFolderSyncPaused(id: id, paused: pause) else {
                return .failure(id: request.id, method: request.method, code: "not_found",
                                message: "Sync rule '\(id)' not found", exitCode: 1, retryable: false)
            }
            return .success(id: request.id, method: request.method, result: ["rule": ruleToJSON(rule)])

        case "sync.remove":
            guard let id = request.params["name"]?.stringValue, !id.isEmpty else {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Param 'name' is required", exitCode: 1, retryable: false)
            }
            let keepTag = request.params["keepTag"]?.boolValue ?? false
            guard let removed = removeFolderSyncRule(id: id, keepTag: keepTag) else {
                return .failure(id: request.id, method: request.method, code: "not_found",
                                message: "Sync rule '\(id)' not found", exitCode: 1, retryable: false)
            }
            return .success(id: request.id, method: request.method, result: [
                "removed": .string(removed.id),
                "macPath": .string(removed.macPath),
                "filesDeleted": .bool(false)
            ])

        default:
            return .failure(id: request.id, method: request.method, code: "unknown_method",
                            message: "Unknown method '\(request.method)'", exitCode: 1)
        }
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
            "onConnect": .bool(rule.onConnect),
            "paused": .bool(rule.paused),
            "readOnly": .bool(rule.readOnly),
            "applyVisuals": .bool(rule.applyVisuals),
            "status": .string(activeFolderSyncId == rule.id ? FolderSyncRule.Status.syncing.rawValue : rule.lastStatus.rawValue)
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
