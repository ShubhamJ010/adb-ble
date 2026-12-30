import AdbBleControl
import Foundation

extension ControlStore {
    // MARK: files.* (read-only phone storage search)
    /// Path-param lengths + types shared by boundary validation and the
    /// files.* handlers. `files.find` range checks live in `filesFindQuery`.
    func validatePhonePathParams(_ request: ControlRequest) -> ControlResponse? {
        for key in ["path", "root", "dest", "pattern"] {
            guard let raw = request.params[key], raw != .null else { continue }
            guard let value = raw.stringValue else {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Param '\(key)' must be a string", exitCode: 1, retryable: false)
            }
            let limit = key == "pattern" ? 200 : 1024
            if value.count > limit {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Param '\(key)' exceeds \(limit) characters", exitCode: 1, retryable: false)
            }
        }
        return nil
    }

    /// Parses + bounds-checks `files.find` params into a typed walk query.
    func filesFindQuery(_ request: ControlRequest) -> (query: PhoneFs.FindQuery?, failure: ControlResponse?) {
        func invalid(_ message: String) -> (query: PhoneFs.FindQuery?, failure: ControlResponse?) {
            (nil, .failure(id: request.id, method: request.method, code: "invalid_params",
                           message: message, exitCode: 1, retryable: false))
        }
        if let failure = validateFindParamTypes(request) { return (nil, failure) }
        var query = PhoneFs.FindQuery()
        query.root = request.params["root"]?.stringValue ?? "/"
        if query.root.isEmpty { query.root = "/" }
        query.pattern = request.params["pattern"]?.stringValue
        if let rawType = request.params["type"]?.stringValue {
            switch rawType.lowercased() {
            case "file", "files": query.wantDirectory = false
            case "dir", "directory", "directories": query.wantDirectory = true
            case "any": query.wantDirectory = nil
            default: return invalid("Param 'type' must be file, dir, or any")
            }
        }
        if let failure = applyFindFilters(&query, request: request) { return (nil, failure) }
        return (query, nil)
    }

    private func validateFindParamTypes(_ request: ControlRequest) -> ControlResponse? {
        func invalid(_ message: String) -> ControlResponse? {
            .failure(id: request.id, method: request.method, code: "invalid_params",
                     message: message, exitCode: 1, retryable: false)
        }
        // Wrong-typed params are errors, never silent defaults.
        for key in ["root", "pattern", "type", "modifiedAfter"] {
            if let raw = request.params[key], raw != .null, raw.stringValue == nil {
                return invalid("Param '\(key)' must be a string")
            }
        }
        for key in ["minSize", "maxDepth", "maxResults", "timeout"] {
            if let raw = request.params[key], raw != .null, raw.intValue == nil {
                return invalid("Param '\(key)' must be an integer")
            }
        }
        if let raw = request.params["refresh"], raw != .null, raw.boolValue == nil {
            return invalid("Param 'refresh' must be a bool")
        }
        if let raw = request.params["ext"], raw != .null, raw.arrayValue == nil, raw.stringValue == nil {
            return invalid("Param 'ext' must be a string or array of strings")
        }
        return nil
    }

    private func applyFindFilters(
        _ query: inout PhoneFs.FindQuery,
        request: ControlRequest
    ) -> ControlResponse? {
        func invalid(_ message: String) -> ControlResponse? {
            .failure(id: request.id, method: request.method, code: "invalid_params",
                     message: message, exitCode: 1, retryable: false)
        }
        if let exts = request.params["ext"] {
            let raw = exts.arrayValue?.compactMap(\.stringValue)
                ?? exts.stringValue.map { [$0] } ?? []
            let cleaned = raw.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }
            guard cleaned.count <= 20,
                  cleaned.allSatisfy({ !$0.isEmpty && $0.count <= 10 && $0.allSatisfy { $0.isLetter || $0.isNumber } })
            else { return invalid("Param 'ext' must be up to 20 alphanumeric extensions") }
            query.extensions = cleaned
        }
        if let minSize = request.params["minSize"]?.intValue {
            guard minSize >= 0 else { return invalid("Param 'minSize' must be >= 0") }
            query.minSize = Int64(minSize)
        }
        if let rawAfter = request.params["modifiedAfter"]?.stringValue {
            guard let date = Self.parseAPIDate(rawAfter) else {
                return invalid("Param 'modifiedAfter' must be ISO8601 (e.g. 2026-01-01)")
            }
            query.modifiedAfter = date
        }
        if let maxDepth = request.params["maxDepth"]?.intValue {
            guard (1...12).contains(maxDepth) else { return invalid("Param 'maxDepth' must be 1...12") }
            query.maxDepth = maxDepth
        }
        if let maxResults = request.params["maxResults"]?.intValue {
            guard (1...1000).contains(maxResults) else { return invalid("Param 'maxResults' must be 1...1000") }
            query.maxResults = maxResults
        }
        if let timeout = request.params["timeout"]?.intValue {
            guard (1...60).contains(timeout) else { return invalid("Param 'timeout' must be 1...60 seconds") }
            query.timeout = TimeInterval(timeout)
        }
        query.useCache = request.params["refresh"]?.boolValue != true
        return nil
    }

    private static func parseAPIDate(_ raw: String) -> Date? {
        if let date = ISO8601DateFormatter().date(from: raw) { return date }
        let dayOnly = DateFormatter()
        dayOnly.calendar = Calendar(identifier: .gregorian)
        dayOnly.timeZone = TimeZone(secondsFromGMT: 0)
        dayOnly.locale = Locale(identifier: "en_US_POSIX")
        dayOnly.dateFormat = "yyyy-MM-dd"
        return dayOnly.date(from: raw)
    }

    private func filesEntryJSON(path: String, entry: FsEntry) -> JSONValue {
        .object([
            "path": .string(path),
            "name": .string(entry.name),
            "size": .int(Int(entry.size)),
            "modified": .string(ISO8601DateFormatter().string(from: entry.modified)),
            "isDirectory": .bool(entry.isDirectory)
        ])
    }

    private func filesFailure(id: String, method: String, error: Error) -> ControlResponse {
        switch error {
        case FsError.needsPermission:
            return .failure(id: id, method: method, code: "fs_permission",
                            message: "Grant “All files access” to ADB BLE on the Android", exitCode: 1, retryable: false)
        case FsError.unreachable:
            return .failure(id: id, method: method, code: "fs_unreachable",
                            message: "Android file server did not answer — keep the Android on this Wi-Fi", exitCode: 1, retryable: true)
        case FsError.failed(404):
            return .failure(id: id, method: method, code: "file_not_found",
                            message: "Phone path not found", exitCode: 1, retryable: false)
        case FsError.failed(let code):
            return .failure(id: id, method: method, code: "fs_error",
                            message: "Android storage request failed (HTTP \(code))", exitCode: 1, retryable: code >= 500)
        default:
            if !link.isGattConnected {
                return bleFailure(id: id, method: method)
            }
            return .failure(id: id, method: method, code: "fs_error",
                            message: error.localizedDescription, exitCode: 1, retryable: true)
        }
    }

    private func filesGuard(id: String, method: String) -> ControlResponse? {
        guard link.isGattConnected else {
            return bleFailure(id: id, method: method)
        }
        return nil
    }

    @MainActor
    func handleFilesList(_ request: ControlRequest) async -> ControlResponse {
        if let refusal = filesGuard(id: request.id, method: request.method) { return refusal }
        if let failure = validatePhonePathParams(request) { return failure }
        let path = request.params["path"]?.stringValue ?? "/"
        do {
            let fs = try await transferStore.fsClient()
            let entries = try await fs.list(path, useCache: request.params["refresh"]?.boolValue != true)
            let items = entries.map {
                filesEntryJSON(path: PhoneFs.childPath(path, $0.name), entry: $0)
            }
            return .success(id: request.id, method: request.method, result: [
                "path": .string(path),
                "count": .int(items.count),
                "entries": .array(items)
            ])
        } catch {
            return filesFailure(id: request.id, method: request.method, error: error)
        }
    }

    @MainActor
    func handleFilesStat(_ request: ControlRequest) async -> ControlResponse {
        if let refusal = filesGuard(id: request.id, method: request.method) { return refusal }
        if let failure = validatePhonePathParams(request) { return failure }
        guard let path = request.params["path"]?.stringValue, !path.isEmpty else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Missing required param 'path'", exitCode: 1, retryable: false)
        }
        do {
            let fs = try await transferStore.fsClient()
            let stat = try await fs.stat(path)
            // Android storage accepts any case and echoes the requested casing
            // back. Canonicalize every component (not just the leaf) by
            // walking listings, so the returned path works verbatim over
            // WebDAV/rclone. A level that fails to list keeps requested
            // casing for the remainder (stat already succeeded case-folded).
            let (canonicalPath, canonicalName) = await PhoneFs.canonicalPhonePath(fs: fs, path: path)
            return .success(id: request.id, method: request.method, result: [
                "path": .string(canonicalPath),
                "name": .string(canonicalName),
                "isDirectory": .bool(stat.isDirectory),
                "size": .int(Int(stat.size)),
                "modified": .string(ISO8601DateFormatter().string(from: stat.modified)),
                "partSize": .int(Int(stat.partSize))
            ])
        } catch {
            return filesFailure(id: request.id, method: request.method, error: error)
        }
    }

    /// Exact-case path for `path`: each component resolved against its
    /// parent listing (exact match first, then case-insensitive — same rule
    /// as WebDAV). Stops canonicalizing at the first unlistable level.
    static func canonicalPhonePath(fs: PhoneFs, path: String) async -> (path: String, name: String) {
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty else { return ("/", "/") }
        var resolved: [String] = []
        var current = "/"
        for component in components {
            guard let entries = try? await fs.list(current),
                  let entry = WebDavServer.matchEntry(name: component, in: entries)
            else { break }
            resolved.append(entry.name)
            current = PhoneFs.childPath(current, entry.name)
        }
        if resolved.count == components.count {
            return (current, resolved.last ?? "/")
        }
        let remainder = components[resolved.count...]
        let prefix = resolved.isEmpty ? "" : "/" + resolved.joined(separator: "/")
        return (prefix + "/" + remainder.joined(separator: "/"), components.last ?? "/")
    }

    /// Per-path error entry for multi-download, mirroring `filesFailure` codes.
    private func filesPathError(path: String, error: Error) -> (entry: JSONValue, code: String, retryable: Bool) {
        let code: String
        let message: String
        let retryable: Bool
        switch error {
        case FsError.needsPermission:
            code = "fs_permission"; message = "Grant “All files access” to ADB BLE on the Android"; retryable = false
        case FsError.unreachable:
            code = "fs_unreachable"; message = "Android file server did not answer — keep the Android on this Wi-Fi"; retryable = true
        case FsError.failed(404):
            code = "file_not_found"; message = "Phone path not found"; retryable = false
        case FsError.failed(let status):
            code = "fs_error"; message = "Android storage request failed (HTTP \(status))"; retryable = status >= 500
        default:
            code = "fs_error"; message = error.localizedDescription; retryable = true
        }
        let entry = JSONValue.object([
            "path": .string(path), "code": .string(code), "message": .string(message)
        ])
        return (entry, code, retryable)
    }

    /// Recursive file enumeration for a directory download, rel paths preserved.
    private func collectDownloadFiles(
        _ fs: PhoneFs, dir: String, relPrefix: String, cap: Int
    ) async throws -> [(phonePath: String, rel: String)] {
        var out: [(String, String)] = []
        for entry in try await fs.list(dir) {
            if out.count >= cap { return out }
            let childRel = relPrefix.isEmpty ? entry.name : relPrefix + "/" + entry.name
            let childPath = PhoneFs.childPath(dir, entry.name)
            if entry.isDirectory {
                out += try await collectDownloadFiles(fs, dir: childPath, relPrefix: childRel, cap: cap)
            } else {
                out.append((childPath, childRel))
            }
        }
        return out
    }

    @MainActor
    func handleFilesDownload(_ request: ControlRequest) async -> ControlResponse {
        if let refusal = filesGuard(id: request.id, method: request.method) { return refusal }
        if let failure = validatePhonePathParams(request) { return failure }
        if let raw = request.params["waiting"], raw != .null, raw.boolValue == nil {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Param 'waiting' must be a bool", exitCode: 1, retryable: false)
        }
        let overwrite = request.params["overwrite"]?.boolValue ?? false
        if request.params["waiting"]?.boolValue == true {
            return await handleFilesDownloadWaiting(request)
        }
        guard let paths = validatedDownloadPaths(request) else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Missing non-empty 'paths' array (at most 100 paths of 1024 chars, or set 'waiting')",
                            exitCode: 1, retryable: false)
        }
        let fs: PhoneFs
        do { fs = try await transferStore.fsClient() } catch {
            return filesFailure(id: request.id, method: request.method, error: error)
        }
        let (destFileURL, destDirURL) = resolveDownloadDest(request, singlePath: paths.count == 1)
        try? FileManager.default.createDirectory(at: destDirURL, withIntermediateDirectories: true)

        var downloaded: [JSONValue] = []
        var errors: [JSONValue] = []
        var anyRetryable = false
        var firstLocalPath: String?
        for path in paths {
            let outcome = await downloadOneRequestedPath(
                fs: fs, path: path, destFileURL: destFileURL, destDirURL: destDirURL, overwrite: overwrite
            )
            downloaded.append(contentsOf: outcome.downloaded)
            errors.append(contentsOf: outcome.errors)
            anyRetryable = anyRetryable || outcome.anyRetryable
            if firstLocalPath == nil { firstLocalPath = outcome.firstLocalPath }
        }
        return buildDownloadResponse(
            request: request, requestedCount: paths.count, downloaded: downloaded,
            errors: errors, anyRetryable: anyRetryable,
            hintURL: downloaded.count == 1 ? (firstLocalPath ?? destDirURL.path) : destDirURL.path
        )
    }

    @MainActor
    private func handleFilesDownloadWaiting(_ request: ControlRequest) async -> ControlResponse {
        // --waiting: pull the phone Share Sheet batch through the pill engine.
        guard (request.params["paths"]?.arrayValue ?? []).isEmpty else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Param 'waiting' takes no 'paths'", exitCode: 1, retryable: false)
        }
        let baselineId = transferStore.transfer?.id
        transferStore.downloadAllShares()
        var startedResult: [String: JSONValue] = [
            "waiting": .bool(true), "started": .bool(true), "pendingShares": .int(transferStore.phoneShareCount)
        ]
        if let current = transferStore.transfer, current.id != baselineId {
            startedResult["transferId"] = .string(current.id.uuidString)
            startedResult["transfer"] = .object(transferSnapshot(current))
        }
        if request.wait {
            return await awaitShareSettled(
                id: request.id, method: request.method,
                baselineId: baselineId, startedResult: startedResult, allowNoTransfer: true
            )
        }
        return .success(id: request.id, method: request.method, result: startedResult,
                        next: ["Poll 'adbble status' for transfer.phase"])
    }

    private func validatedDownloadPaths(_ request: ControlRequest) -> [String]? {
        guard let rawPaths = request.params["paths"]?.arrayValue,
              !rawPaths.isEmpty, rawPaths.allSatisfy({ $0.stringValue != nil })
        else { return nil }
        let paths = rawPaths.compactMap(\.stringValue)
        guard paths.count <= 100, paths.allSatisfy({ !$0.isEmpty && $0.count <= 1024 }) else { return nil }
        return paths
    }

    private func resolveDownloadDest(_ request: ControlRequest, singlePath: Bool) -> (file: URL?, dir: URL) {
        let downloadsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads", isDirectory: true)
        guard let destRaw = request.params["dest"]?.stringValue, !destRaw.isEmpty else {
            return (nil, downloadsDir)
        }
        let expanded = (destRaw as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        let existsAsDir = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue
        if singlePath && !existsAsDir { return (URL(fileURLWithPath: expanded), downloadsDir) }
        return (nil, URL(fileURLWithPath: expanded, isDirectory: true))
    }

    private func downloadOneRequestedPath(
        fs: PhoneFs, path: String, destFileURL: URL?, destDirURL: URL, overwrite: Bool
    ) async -> (downloaded: [JSONValue], errors: [JSONValue], anyRetryable: Bool, firstLocalPath: String?) {
        var downloaded: [JSONValue] = []
        var errors: [JSONValue] = []
        var anyRetryable = false
        var firstLocalPath: String?
        func recordError(_ errPath: String, _ error: Error) {
            let mapped = filesPathError(path: errPath, error: error)
            errors.append(mapped.entry)
            anyRetryable = anyRetryable || mapped.retryable
        }
        do {
            let stat = try await fs.stat(path)
            let name = (path as NSString).lastPathComponent
            if stat.isDirectory {
                let baseDir = destFileURL ?? destDirURL
                let files = try await collectDownloadFiles(fs, dir: path, relPrefix: "", cap: 1000)
                if files.count >= 1000 {
                    errors.append(.object([
                        "path": .string(path), "code": .string("too_many_files"),
                        "message": .string("Directory exceeds 1000 files; narrow the path")
                    ]))
                    return (downloaded, errors, anyRetryable, firstLocalPath)
                }
                for file in files {
                    let destURL = baseDir.appendingPathComponent(TransferStore.safeFileName(name), isDirectory: true)
                        .appendingPathComponent(file.rel)
                    let outcome = await downloadSingleFile(fs: fs, phonePath: file.phonePath, destURL: destURL, reportedSize: nil, overwrite: overwrite)
                    if let entry = outcome.entry { downloaded.append(entry); if firstLocalPath == nil { firstLocalPath = destURL.path } }
                    if let error = outcome.error { recordError(file.phonePath, error) }
                    if let exists = outcome.existsError { errors.append(exists) }
                }
            } else {
                let destURL = destFileURL ?? destDirURL.appendingPathComponent(name)
                let outcome = await downloadSingleFile(fs: fs, phonePath: path, destURL: destURL, reportedSize: stat.size, overwrite: overwrite)
                if let entry = outcome.entry { downloaded.append(entry); firstLocalPath = destURL.path }
                if let error = outcome.error { recordError(path, error) }
                if let exists = outcome.existsError { errors.append(exists) }
            }
        } catch {
            recordError(path, error)
        }
        return (downloaded, errors, anyRetryable, firstLocalPath)
    }

    private func downloadSingleFile(
        fs: PhoneFs, phonePath: String, destURL: URL, reportedSize: Int64?, overwrite: Bool
    ) async -> (entry: JSONValue?, existsError: JSONValue?, error: Error?) {
        if FileManager.default.fileExists(atPath: destURL.path), !overwrite {
            return (nil, .object([
                "path": .string(phonePath), "code": .string("file_exists"),
                "message": .string("Destination exists: \(destURL.path) (retry with --force to overwrite)")
            ]), nil)
        }
        do {
            let written = try await fs.download(phonePath, to: destURL)
            let size = reportedSize.map { Int($0) } ?? Int(written)
            return (.object([
                "path": .string(phonePath),
                "name": .string((phonePath as NSString).lastPathComponent),
                "size": .int(size),
                "bytesWritten": .int(Int(written)),
                "localPath": .string(destURL.path)
            ]), nil, nil)
        } catch {
            return (nil, nil, error)
        }
    }

    private func buildDownloadResponse(
        request: ControlRequest, requestedCount: Int, downloaded: [JSONValue],
        errors: [JSONValue], anyRetryable: Bool, hintURL: String
    ) -> ControlResponse {
        var result: [String: JSONValue] = [
            "count": .int(downloaded.count), "downloaded": .array(downloaded), "errors": .array(errors)
        ]
        if errors.isEmpty {
            return .success(id: request.id, method: request.method, result: result, next: ["open '\(hintURL)'"])
        }
        result["requested"] = .int(requestedCount)
        return ControlResponse(
            id: request.id, ok: false, result: result,
            error: ControlError(
                code: "partial_failure",
                message: "\(errors.count) path error(s) while downloading \(requestedCount) requested path(s); successes are listed in result.downloaded",
                exitCode: 1, retryable: anyRetryable
            ),
            meta: ControlMeta(method: request.method)
        )
    }

    @MainActor
    func handleFilesUpload(_ request: ControlRequest) async -> ControlResponse {
        if let refusal = filesGuard(id: request.id, method: request.method) { return refusal }
        if let failure = validatePhonePathParams(request) { return failure }
        guard let rawPaths = request.params["paths"]?.arrayValue,
              !rawPaths.isEmpty, rawPaths.allSatisfy({ $0.stringValue != nil })
        else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Missing non-empty 'paths' array of strings", exitCode: 1, retryable: false)
        }
        let rawList = rawPaths.compactMap(\.stringValue)
        guard rawList.count <= 100, rawList.allSatisfy({ !$0.isEmpty && $0.count <= 4096 }) else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Param 'paths' allows at most 100 non-empty paths of 4096 characters",
                            exitCode: 1, retryable: false)
        }
        // Phone dest: /sdcard-relative folder, no parent escapes (the phone
        // re-checks canonical paths, this refuses nonsense at the boundary).
        var dest = "/Download"
        if let destRaw = request.params["dest"]?.stringValue {
            dest = destRaw
        }
        let destParts = dest.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard dest.hasPrefix("/"), !destParts.isEmpty, !destParts.contains(".."), dest.count <= 1024 else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Param 'dest' must be a /sdcard folder path like /Download or /Pictures/Sent (no '..')",
                            exitCode: 1, retryable: false)
        }
        dest = "/" + destParts.joined(separator: "/")
        let overwrite = request.params["overwrite"]?.boolValue ?? false

        let urls = rawList.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        for url in urls where !FileManager.default.fileExists(atPath: url.path) {
            return .failure(id: request.id, method: request.method, code: "file_not_found",
                            message: "Path does not exist: \(url.path)", exitCode: 1, retryable: false)
        }
        // Honest start: shareToPhone silently no-ops while a transfer is
        // active, so refuse here instead of returning a lying `started`.
        if transferStore.transfer?.isActive == true || transferStore.transfer?.phase == .awaitingAcceptance {
            return .failure(id: request.id, method: request.method, code: "transfer_busy",
                            message: "Another transfer is still in progress", exitCode: 1, retryable: true)
        }
        // Single item lands directly in dest: refuse a silent replace unless
        // overwrite. Multi items land in a fresh batch folder, never collide.
        if urls.count == 1, !overwrite {
            do {
                let fs = try await transferStore.fsClient()
                let candidate = dest + "/" + TransferStore.safeFileName(urls[0].lastPathComponent)
                if (try? await fs.stat(candidate)) != nil {
                    return .failure(id: request.id, method: request.method, code: "file_exists",
                                    message: "Destination exists on phone: \(candidate) (retry with --force to overwrite)",
                                    exitCode: 1, retryable: false)
                }
            } catch {
                return filesFailure(id: request.id, method: request.method, error: error)
            }
        }
        let baselineId = transferStore.transfer?.id
        transferStore.shareToPhone(urls, destFolder: dest)
        var startedResult: [String: JSONValue] = [
            "started": .bool(true),
            "count": .int(urls.count),
            "dest": .string(dest)
        ]
        if let current = transferStore.transfer {
            startedResult["transferId"] = .string(current.id.uuidString)
            startedResult["transfer"] = .object(transferSnapshot(current))
        }
        if request.wait {
            return await awaitShareSettled(
                id: request.id, method: request.method,
                baselineId: baselineId, startedResult: startedResult, allowNoTransfer: false
            )
        }
        return .success(id: request.id, method: request.method, result: startedResult,
                        next: ["Poll 'adbble status' for transfer.phase"])
    }

    @MainActor
    func handleFilesFind(_ request: ControlRequest) async -> ControlResponse {
        if let refusal = filesGuard(id: request.id, method: request.method) { return refusal }
        let parsed = filesFindQuery(request)
        if let failure = parsed.failure { return failure }
        guard let query = parsed.query else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Invalid files.find params", exitCode: 1, retryable: false)
        }
        if let failure = validatePhonePathParams(request) { return failure }
        do {
            let fs = try await transferStore.fsClient()
            let found = try await fs.find(query)
            let items = found.hits.map {
                filesEntryJSON(path: $0.path, entry: FsEntry(
                    name: $0.name, isDirectory: $0.isDirectory, size: $0.size, modified: $0.modified
                ))
            }
            var result: [String: JSONValue] = [
                "root": .string(query.root),
                "count": .int(items.count),
                "truncated": .bool(found.truncated),
                "scannedDirs": .int(found.scannedDirs),
                "scannedEntries": .int(found.scannedEntries),
                "elapsedMs": .int(Int(found.elapsed * 1000)),
                "errors": .array(found.errors.map(JSONValue.string)),
                "entries": .array(items)
            ]
            if let pattern = query.pattern { result["pattern"] = .string(pattern) }
            let nextHints = found.truncated
                ? ["Narrow --root or raise --max-results/--timeout, then retry 'adbble files find'"]
                : nil
            return .success(id: request.id, method: request.method, result: result, next: nextHints)
        } catch {
            return filesFailure(id: request.id, method: request.method, error: error)
        }
    }
}
