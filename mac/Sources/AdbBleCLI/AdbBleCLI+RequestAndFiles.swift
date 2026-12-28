import AdbBleControl
import Darwin
import Foundation

extension AdbBleCLI {
    static func runRequest(_ base: ControlRequest, parsed: ParsedCLI) {
        let descriptor = ControlCommandSchema.descriptor(for: base.method)
        // Destructive gate (CLI-fast-fail; server enforces independently for
        // raw socket callers). Dry-run never needs confirmation.
        if descriptor?.destructive == true, !parsed.yes, !parsed.dryRun {
            failLocal(
                code: "confirmation_required",
                message: "'\(base.method)' is destructive — retry with --yes to confirm",
                format: parsed.format,
                exitCode: 1,
                retryable: false
            )
        }

        // `--wait` is server-side for files.upload / files.download
        // --waiting: the handler captures the transfer identity at start
        // (so a stale pill state can never latch the wait) and returns its
        // terminal phase. The read deadline must outlast the server's
        // 1800s settle cap. Plain files.download is synchronous and
        // ignores it.
        let waits = parsed.wait && !parsed.dryRun
            && (base.method == "files.upload" || base.method == "files.download")
        let request = ControlRequest(
            id: base.id,
            method: base.method,
            params: base.params,
            dryRun: parsed.dryRun,
            wait: waits,
            idempotencyKey: parsed.idempotencyKey,
            confirm: parsed.yes
        )

        let response = exchange(request, format: parsed.format, timeoutSeconds: waits ? 1830 : 600)

        if parsed.format == .json {
            printJSON(response)
        } else {
            printHumanResponse(response, quiet: parsed.quiet)
        }

        if response.ok {
            exit(0)
        } else {
            exit(response.error?.exitCode ?? 1)
        }
    }

    /// One socket round-trip. Transport failures exit locally with the same
    /// codes as before; a wedged app hits the read deadline instead of
    /// hanging forever.
    static func exchange(_ request: ControlRequest, format: OutputFormat, timeoutSeconds: Int = 600) -> ControlResponse {
        let sockPath = ControlSocketConfig.socketURL.path
        guard FileManager.default.fileExists(atPath: sockPath) else {
            failLocal(
                code: "control_disabled",
                message: "Control socket missing at \(sockPath). Launch AdbBle and enable 'Local Agent Control' in Settings -> AI Agentic.",
                format: format,
                exitCode: 2
            )
        }

        let fd = ControlSocket.connect(path: sockPath)
        guard fd >= 0 else {
            failLocal(code: "app_unreachable", message: "Cannot connect to AdbBle control socket (errno \(errno)). Ensure AdbBle is running.", format: format, exitCode: 2)
        }
        defer { close(fd) }

        guard var payload = try? JSONEncoder().encode(request) else {
            failLocal(code: "encode_error", message: "Failed to encode request", format: format, exitCode: 1)
        }
        payload.append(0x0A)
        guard ControlSocket.writeAll(fd: fd, data: payload) else {
            failLocal(code: "write_error", message: "Failed to write request to socket", format: format, exitCode: 2)
        }

        let line = ControlSocket.readLine(fd: fd, maxBytes: 1024 * 1024, timeoutSeconds: timeoutSeconds)
        guard let response = try? JSONDecoder().decode(ControlResponse.self, from: line) else {
            failLocal(code: "invalid_response", message: "Malformed response from AdbBle (or read timed out after \(timeoutSeconds)s)", format: format, exitCode: 2)
        }
        return response
    }

    /// `files find` flag parsing — boundary validation for the typed params;
    /// the server re-validates ranges for raw socket callers.
    static func runFilesFind(_ args: [String], parsed: ParsedCLI) {
        if wantsHelp(args) {
            printSubcommandHelp("files.find", format: parsed.format)
            exit(0)
        }
        var params: [String: JSONValue] = [:]
        var pattern: String?
        var i = 0
        func value(after flag: String) -> String {
            guard i + 1 < args.count else {
                failLocal(code: "invalid_params", message: "\(flag) requires a value", format: parsed.format, exitCode: 1)
            }
            i += 1
            return args[i]
        }
        func intValue(after flag: String) -> Int {
            let raw = value(after: flag)
            guard let n = Int(raw) else {
                failLocal(code: "invalid_params", message: "\(flag) requires an integer, got '\(raw)'", format: parsed.format, exitCode: 1)
            }
            return n
        }
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--root": params["root"] = .string(value(after: arg))
            case "--ext":
                let raw = value(after: arg)
                params["ext"] = .array(raw.split(separator: ",").map { .string(String($0)) })
            case "--type": params["type"] = .string(value(after: arg))
            case "--modified-after": params["modifiedAfter"] = .string(value(after: arg))
            case "--min-size":
                let raw = value(after: arg)
                guard let bytes = parseByteSize(raw) else {
                    failLocal(code: "invalid_params", message: "--min-size expects bytes or KB/MB/GB, got '\(raw)'", format: parsed.format, exitCode: 1)
                }
                params["minSize"] = .int(Int(bytes))
            case "--depth": params["maxDepth"] = .int(intValue(after: arg))
            case "--max-results": params["maxResults"] = .int(intValue(after: arg))
            case "--timeout": params["timeout"] = .int(intValue(after: arg))
            case "--refresh": params["refresh"] = .bool(true)
            default:
                if arg.hasPrefix("--") {
                    failLocal(code: "invalid_params", message: "Unknown flag '\(arg)'. Run 'adbble files --help'.", format: parsed.format, exitCode: 1)
                }
                if pattern == nil {
                    pattern = arg
                } else {
                    failLocal(code: "invalid_params", message: "Unexpected extra argument '\(arg)'. Usage: adbble files find [pattern] [options]", format: parsed.format, exitCode: 1)
                }
            }
            i += 1
        }
        if let pattern { params["pattern"] = .string(pattern) }
        runRequest(ControlRequest(method: "files.find", params: params), parsed: parsed)
    }

    static func parseByteSize(_ raw: String) -> Int64? {
        var text = raw.trimmingCharacters(in: .whitespaces).uppercased()
        var multiplier: Int64 = 1
        for (suffix, factor) in [("GB", 1024 * 1024 * 1024), ("MB", 1024 * 1024), ("KB", 1024)] where text.hasSuffix(suffix) {
            multiplier = Int64(factor)
            text = String(text.dropLast(suffix.count))
            break
        }
        guard let n = Int64(text), n >= 0 else { return nil }
        return n * multiplier
    }

    // MARK: - Formatting & Help

    static func printJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    /// Local (offline) success envelope — same shape as server responses so
    /// piped stdout is always one parseable JSON object.
    static func cliSuccess(method: String, result: [String: JSONValue]) -> ControlResponse {
        .success(id: "cli", method: method, result: result)
    }

    private static func printEntries(_ entries: [JSONValue], result: [String: JSONValue], quiet: Bool) {
        for entry in entries {
            guard let path = entry.objectValue?["path"]?.stringValue else { continue }
            if entry.objectValue?["isDirectory"]?.boolValue == true {
                print("\(path)/")
            } else if let size = entry.objectValue?["size"]?.intValue {
                print("\(path)  (\(size) B)")
            } else {
                print(path)
            }
        }
        guard !quiet else { return }
        if let errors = result["errors"]?.arrayValue, !errors.isEmpty {
            for item in errors {
                if let message = item.stringValue {
                    FileHandle.standardError.write(Data("warn: \(message)\n".utf8))
                }
            }
        }
        if result["truncated"]?.boolValue == true {
            FileHandle.standardError.write(Data("note: results truncated (limit, deadline, or unreadable folders)\n".utf8))
        }
    }

    static func printHumanResponse(_ response: ControlResponse, quiet: Bool = false) {
        if response.ok {
            guard let result = response.result else {
                print("ok")
                return
            }
            if let lines = result["lines"]?.arrayValue {
                for item in lines {
                    if let s = item.stringValue { print(s) }
                }
                return
            }
            if let entries = result["entries"]?.arrayValue {
                printEntries(entries, result: result, quiet: quiet)
                return
            }
            for key in result.keys.sorted() {
                print("\(key): \(renderValue(result[key]!))")
            }
            printNext(response.next)
        } else if let err = response.error {
            let hint = err.retryable ? " (retryable)" : ""
            let recovery = err.hint.map { "\nhint: \($0)" } ?? ""
            FileHandle.standardError.write(Data("error [\(err.code)]: \(err.message)\(hint)\(recovery)\n".utf8))
            printNext(response.next)
        }
    }

    static func printNext(_ next: [String]?) {
        guard let next, !next.isEmpty else { return }
        for line in next {
            print("next: \(line)")
        }
    }

    static func renderValue(_ val: JSONValue) -> String {
        switch val {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return "\(i)"
        case .double(let d): return "\(d)"
        case .string(let s): return s
        case .array(let a): return "[\(a.map(renderValue).joined(separator: ", "))]"
        case .object(let o): return "{\(o.keys.sorted().map { "\($0): \(renderValue(o[$0]!))" }.joined(separator: ", "))}"
        }
    }

    static func failLocal(code: String, message: String, format: OutputFormat, exitCode: Int32, retryable: Bool? = nil) -> Never {
        let failure = ControlResponse.failure(id: "cli", method: "cli", code: code, message: message, exitCode: exitCode, retryable: retryable)
        if format == .json {
            printJSON(failure)
        } else {
            let recovery = failure.error?.hint.map { "\nhint: \($0)" } ?? ""
            FileHandle.standardError.write(Data("error [\(code)]: \(message)\(recovery)\n".utf8))
        }
        exit(exitCode)
    }

    static func emitVersion(format: OutputFormat) {
        let result: [String: JSONValue] = [
            "schemaVersion": .string(ControlSocketConfig.schemaVersion),
            "cliVersion": .string(ControlSocketConfig.schemaVersion)
        ]
        if format == .json {
            printJSON(cliSuccess(method: "version", result: result))
        } else {
            print("adbble \(ControlSocketConfig.schemaVersion) (schema \(ControlSocketConfig.schemaVersion))")
        }
    }

    /// `doctor`: socket-file checks run locally (works with the app down);
    /// reachability/BLE/ADB come from one short-deadline `status` call when
    /// the socket answers. Exit 0 iff ready (socket present+0600+answered).
}
