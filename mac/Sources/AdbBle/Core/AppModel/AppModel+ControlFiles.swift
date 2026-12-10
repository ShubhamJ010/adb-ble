import AdbBleControl
import Foundation

extension AppModel {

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
        return (query, nil)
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
            if !isGattConnected {
                return bleFailure(id: id, method: method)
            }
            return .failure(id: id, method: method, code: "fs_error",
                            message: error.localizedDescription, exitCode: 1, retryable: true)
        }
    }

    private func filesGuard(id: String, method: String) -> ControlResponse? {
        guard isGattConnected else {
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
            let fs = try await fsClient()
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
            let fs = try await fsClient()
            let stat = try await fs.stat(path)
            return .success(id: request.id, method: request.method, result: [
                "path": .string(path),
                "name": .string((path as NSString).lastPathComponent),
                "isDirectory": .bool(stat.isDirectory),
                "size": .int(Int(stat.size)),
                "modified": .string(ISO8601DateFormatter().string(from: stat.modified)),
                "partSize": .int(Int(stat.partSize))
            ])
        } catch {
            return filesFailure(id: request.id, method: request.method, error: error)
        }
    }

    @MainActor
    func handleFilesDownload(_ request: ControlRequest) async -> ControlResponse {
        if let refusal = filesGuard(id: request.id, method: request.method) { return refusal }
        if let failure = validatePhonePathParams(request) { return failure }
        guard let path = request.params["path"]?.stringValue, !path.isEmpty else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Missing required param 'path'", exitCode: 1, retryable: false)
        }
        let overwrite = request.params["overwrite"]?.boolValue ?? false
        do {
            let fs = try await fsClient()
            let stat = try await fs.stat(path)
            guard !stat.isDirectory else {
                return .failure(id: request.id, method: request.method, code: "invalid_params",
                                message: "Path is a directory; download one file, or use share/mount for folders",
                                exitCode: 1, retryable: false)
            }
            let name = (path as NSString).lastPathComponent
            let destURL: URL
            if let destRaw = request.params["dest"]?.stringValue, !destRaw.isEmpty {
                let expanded = (destRaw as NSString).expandingTildeInPath
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                    destURL = URL(fileURLWithPath: expanded).appendingPathComponent(name)
                } else {
                    destURL = URL(fileURLWithPath: expanded)
                }
            } else {
                destURL = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Downloads", isDirectory: true)
                    .appendingPathComponent(name)
            }
            if FileManager.default.fileExists(atPath: destURL.path), !overwrite {
                return .failure(id: request.id, method: request.method, code: "file_exists",
                                message: "Destination exists: \(destURL.path) (retry with --force to overwrite)",
                                exitCode: 1, retryable: false)
            }
            let written = try await fs.download(path, to: destURL)
            return .success(id: request.id, method: request.method, result: [
                "path": .string(path),
                "name": .string(name),
                "size": .int(Int(stat.size)),
                "bytesWritten": .int(Int(written)),
                "localPath": .string(destURL.path)
            ], next: ["open '\(destURL.path)'"])
        } catch {
            return filesFailure(id: request.id, method: request.method, error: error)
        }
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
            let fs = try await fsClient()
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
