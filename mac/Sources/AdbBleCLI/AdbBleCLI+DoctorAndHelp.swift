import AdbBleControl
import Darwin
import Foundation

extension AdbBleCLI {
    struct Check { var name: String; var ok: Bool; var detail: String }

    private static func doctorEnvironmentChecks() -> [Check] {
            var envChecks: [Check] = []
        let adbCandidates = [
                ProcessInfo.processInfo.environment["ADB"],
                "/opt/homebrew/bin/adb",
                "/usr/local/bin/adb",
                "/opt/local/bin/adb",
                NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb"
            ].compactMap { $0 }
            let adbPath = adbCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            envChecks.append(Check(
                name: "adbAvailable", ok: adbPath != nil,
                detail: adbPath ?? "adb not found — install platform-tools ('brew install --cask android-platform-tools') or set $ADB"
            ))

            let bundledApkPath = "/Applications/AdbBle.app/Contents/Resources/adb-ble.apk"
            let hasBundledApk = FileManager.default.fileExists(atPath: bundledApkPath)
            envChecks.append(Check(
                name: "bundledApkPresent", ok: hasBundledApk,
                detail: hasBundledApk ? bundledApkPath : "missing at \(bundledApkPath) — install AdbBle.app or run 'make android && make install'"
            ))
        return envChecks
    }

    static func runDoctor(parsed: ParsedCLI) {
        var checks: [Check] = []
        let sockURL = ControlSocketConfig.socketURL
        let dirURL = ControlSocketConfig.directoryURL

        func perms(of url: URL) -> Int? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let number = attrs[.posixPermissions] as? NSNumber else { return nil }
            return number.intValue
        }

        let socketExists = FileManager.default.fileExists(atPath: sockURL.path)
        checks.append(Check(
            name: "socketExists", ok: socketExists,
            detail: socketExists ? sockURL.path : "missing at \(sockURL.path) — launch AdbBle"
        ))
        let socketPerms = perms(of: sockURL)
        checks.append(Check(
            name: "socketPerms0600", ok: socketPerms == 0o600,
            detail: socketPerms.map { String(format: "%04o", $0) } ?? "unreadable"
        ))
        let dirPerms = perms(of: dirURL)
        checks.append(Check(
            name: "dirPerms0700", ok: dirPerms == 0o700,
            detail: dirPerms.map { String(format: "%04o", $0) } ?? "unreadable"
        ))

        var statusResult: [String: JSONValue]?
        if socketExists {
            if let fd = Optional(ControlSocket.connect(path: sockURL.path)), fd >= 0 {
                defer { close(fd) }
                if var payload = try? JSONEncoder().encode(ControlRequest(method: "doctor")) {
                    payload.append(0x0A)
                    if ControlSocket.writeAll(fd: fd, data: payload) {
                        let line = ControlSocket.readLine(fd: fd, maxBytes: 1024 * 1024, timeoutSeconds: 5)
                        statusResult = (try? JSONDecoder().decode(ControlResponse.self, from: line))?.result
                    }
                }
            }
        }
        let reachable = statusResult != nil
        checks.append(Check(
            name: "appReachable", ok: reachable,
            detail: reachable ? "AdbBle answered doctor" : "no answer within 5s — app down or Local Agent Control off"
        ))
        let bleConnected = statusResult?["bleConnected"]?.boolValue ?? false
        checks.append(Check(
            name: "bleConnected", ok: bleConnected,
            detail: reachable ? (bleConnected ? "phone BLE link up" : "phone BLE link down") : "unknown (app unreachable)"
        ))
        let adbConnected = statusResult?["adbConnected"]?.boolValue ?? false
        checks.append(Check(
            name: "adbConnected", ok: adbConnected,
            detail: reachable ? (adbConnected ? "wireless ADB connected" : "ADB idle (use 'adbble adb connect')") : "unknown (app unreachable)"
        ))

        checks.append(contentsOf: doctorEnvironmentChecks())

        let ready = socketExists && socketPerms == 0o600 && dirPerms == 0o700 && reachable
        var result: [String: JSONValue] = [
            "ready": .bool(ready),
            "controlEnabled": .bool(reachable),
            "schemaVersion": .string(ControlSocketConfig.schemaVersion),
            "socketPath": .string(sockURL.path),
            "bleConnected": .bool(bleConnected),
            "adbConnected": .bool(adbConnected),
            "storageMounted": .bool(statusResult?["storageMounted"]?.boolValue ?? false),
            "checks": .array(checks.map {
                .object(["name": .string($0.name), "ok": .bool($0.ok), "detail": .string($0.detail)])
            })
        ]
        if let serial = statusResult?["serial"]?.stringValue {
            result["serial"] = .string(serial)
        }
        let response = ControlResponse.success(
            id: "cli", method: "doctor", result: result,
            next: ready ? nil : ["Ask the user to launch AdbBle and enable Local Agent Control (Settings -> AI Agentic), then re-run 'adbble doctor'"]
        )
        if parsed.format == .json {
            printJSON(response)
        } else {
            printHumanResponse(response)
        }
        exit(ready ? 0 : 2)
    }

    static func emitPrompt(format: OutputFormat) {
        if format == .json {
            printJSON(cliSuccess(method: "prompt", result: ["prompt": .string(ControlSocketConfig.cavemanPrompt)]))
        } else {
            print(ControlSocketConfig.cavemanPrompt)
        }
    }

    static func emitSchema(format: OutputFormat, method: String? = nil) {
        let selected: [ControlCommandDescriptor]
        if let method {
            selected = ControlCommandSchema.all.filter {
                $0.method == method || $0.cli == "adbble \(method)"
            }
            guard !selected.isEmpty else {
                failLocal(code: "unknown_command", message: "Unknown method '\(method)'. Run 'adbble schema'.", format: format, exitCode: 1)
            }
        } else {
            selected = ControlCommandSchema.all
        }

        if format == .json {
            var result: [String: JSONValue] = [
                "schemaVersion": .string(ControlSocketConfig.schemaVersion),
                "commands": ControlCommandSchema.jsonArray(selected)
            ]
            if method == nil {
                var codes: [String: JSONValue] = [:]
                for (code, name) in ControlSocketConfig.exitCodes {
                    codes["\(code)"] = .string(name)
                }
                result["exitCodes"] = .object(codes)
            }
            printJSON(cliSuccess(method: "schema", result: result))
            return
        }
        for cmd in selected {
            let tier = cmd.destructive ? "destructive" : (cmd.mutating ? "mutating" : "read")
            print("\(cmd.cli)  [\(tier), method=\(cmd.method)]\n  \(cmd.summary)")
            for param in cmd.params {
                print("  \(param.name) (\(param.type)\(param.required ? ", required" : ", optional")): \(param.summary)")
            }
            print("  -> \(cmd.result)")
        }
        if method == nil {
            print("\nEXIT CODES: 0 ok · 1 command error · 2 disabled/unreachable · 3 BLE disconnected")
        }
    }

    /// Piped `--help`: command index only (method/cli/summary/tier). The
    /// full typed schema stays one `adbble schema` call away, so agents do
    /// not pay the whole schema on every discovery call.
    static func emitHelpIndex() {
        var index = ControlCommandSchema.all.map { cmd -> JSONValue in
            .object([
                "method": .string(cmd.method),
                "cli": .string(cmd.cli),
                "summary": .string(cmd.summary),
                "tier": .string(cmd.destructive ? "destructive" : (cmd.mutating ? "mutating" : "read"))
            ])
        }
        index.append(.object([
            "method": .string("version"),
            "cli": .string("adbble -V"),
            "summary": .string("Print CLI + schema version (-V, --version)"),
            "tier": .string("read")
        ]))
        let flags: [JSONValue] = [
            ("--json", "Force JSON output (default when piped)", "true"),
            ("--output format", "Output format: json or text (table = text)", "json when piped, text on a TTY"),
            ("--format text|json", "Alias of --output", "json when piped, text on a TTY"),
            ("-q, --quiet", "Suppress text-mode warnings/notes on stderr", "false"),
            ("-V, --version", "Print CLI + schema version", nil),
            ("--no-color", "Accepted no-op (never emits ANSI color)", nil),
            ("--no-input", "Accepted no-op (never prompts)", nil),
            ("--dry-run", "Validate without executing (mutating commands)", "false"),
            ("--yes", "Confirm destructive commands", "false"),
            ("--wait", "Wait server-side for transfer settle (files upload/download)", "false"),
            ("--force", "Overwrite existing dest (files download/upload)", "false"),
            ("--idempotency-key KEY", "Replay-safe retries: same key+params returns first result", nil)
        ].map { name, summary, fallback in
            var object: [String: JSONValue] = ["name": .string(name), "summary": .string(summary)]
            if let fallback { object["default"] = .string(fallback) }
            return .object(object)
        }
        let examples: [JSONValue] = [
            "adbble status",
            "adbble status --output json",
            "adbble files find pan --ext jpg,pdf",
            "adbble files download /Download/report.pdf",
            "adbble mount --headless",
            "adbble mount --headless --output json"
        ].map { .string($0) }
        printJSON(cliSuccess(method: "help", result: [
            "schemaVersion": .string(ControlSocketConfig.schemaVersion),
            "commands": .array(index),
            "flags": .array(flags),
            "examples": .array(examples)
        ]))
    }

    static func printTopLevelHelp(format: OutputFormat) {
        if format == .json {
            emitHelpIndex()
            return
        }
        print("""
        adbble — local AI-agent & CLI controller for AdbBle.app

        USAGE:
          adbble <command> [options]

        COMMANDS:
          status          BLE, ADB, mount, and share status
          adb             Manage wireless ADB (fetch-port, connect, disconnect)
          mount           Mount phone /sdcard in Finder (waits, returns path); --headless = loopback WebDAV URL only, for rclone
          unmount         Unmount phone storage (destructive: --yes)
          files           List, search, stat, download, upload phone storage (list, find, stat, download, upload)
          logs            Read recent AdbBle logs (--tail N [default: 40, max: 200])
          caffeinate      Keep display awake while BLE connected (--ttl N [default: 600, max: 1800] | off)
          stream          Stream a local Mac video to the phone (--pos SEC; `stream stop` ends it)
          mirror          Open the native phone mirror window; trackpad scroll over it drives the phone (`--app <pkg>` shows only that app on a virtual display; `mirror --close` stops it)
          --setup         Set up, update, or reinstall the Android app over ADB (alias: `setup`); guides with next[] when the phone needs connection or approval (`--shizuku` also installs and starts Shizuku)
          shizuku         Install and start Shizuku on the phone over ADB (recommended thedjchi fork); needed for wireless ADB wake
          doctor          Check socket/app/BLE/ADB readiness, adb binary, and bundled APK (works with the app down)
          version         Print CLI + schema version (-V, --version)
          schema          Print machine-readable command schema (schema <method> for one)
          prompt          Print terse setup/usage prompt for AI agents

        EXAMPLES:
          adbble status                                     # machine-readable state (JSON when piped)
          adbble files find pan --ext jpg,pdf               # search phone photos by name/extension
          adbble files download /Download/report.pdf        # -> ~/Downloads/report.pdf
          adbble mount --headless                           # loopback WebDAV URL for rclone, no Finder mount
          adbble sync add "~/MySyncFolder" /MySyncFolder --every 3h
          adbble --setup                                    # install + link the attached phone (default intent add)
          adbble --setup --intent reinstall --yes           # fresh phone app install (erases phone app settings)
          adbble shizuku                                    # install/start Shizuku for wireless ADB wake
          SERIAL=$(adbble adb connect | python3 -c "import sys,json;print(json.load(sys.stdin)['result']['serial'])"); adb -s "$SERIAL" shell ...

        GLOBAL FLAGS:
          --json                  Force JSON output (auto-enabled when stdout is not a TTY)
          --format text|json      Force human-readable or JSON output (--output is an alias; table = text) [default: json piped, text TTY]
          -q, --quiet             Suppress text-mode warnings/notes on stderr (errors still shown)
          --no-color              Accepted no-op: this CLI never emits ANSI color
          --no-input              Accepted no-op: this CLI never prompts (destructive commands need --yes)
          --dry-run               Validate on the server without executing (mutating commands)
          --yes                   Confirm destructive commands (adb disconnect, unmount, setup reinstall)
          --wait                  files upload / download --waiting: wait server-side until the transfer settles
          --force                 files download/upload: overwrite an existing dest
          --idempotency-key KEY   Replay-safe retries: same key+params returns the first result
          --help                  Show help

        EXIT CODES:
          0 ok · 1 command error · 2 control disabled/unreachable · 3 BLE disconnected
        Errors carry code/message/exitCode/retryable; retry only when retryable.
        """)
    }

}
