import Foundation
import Network

/// Runs `adb` transport commands (no shell telemetry polling).
protocol AdbRunning {
    var hasExecutable: Bool { get }
    func pair(endpoint: Endpoint, code: String) async throws -> String
    func connect(to endpoint: Endpoint) async throws -> String
    func disconnect(_ endpoint: Endpoint) async throws -> String
    /// True when the transport reports `device`. An `offline` row is not usable.
    func isReady(serial: String) async -> Bool
    /// Stops the Mac adb daemon. Nothing restarts it until the next explicit connect.
    func killServer() async
    /// Quit-time variant, so app termination cannot orphan a daemon or monitor.
    func killServerSync()
    func getConnectedEndpoints() async -> [Endpoint]
    func trackDevices(onChange: @escaping @Sendable ([Endpoint]) -> Void) -> Task<Void, Never>
    /// Non-spawning check for whether the Mac `adb` daemon is already listening.
    func isServerRunning() async -> Bool
    func listDevices() async -> [AdbDevice]
    func hardwareIdentifier(serial: String) async -> String?
    func isPackageInstalled(_ package: String, serial: String) async -> Bool
    func installApp(atPath path: String, serial: String) async throws -> String
    func uninstallApp(_ package: String, serial: String) async throws -> String
    func shell(_ command: [String], serial: String) async throws -> String
    /// Raw PNG of the phone screen (`adb exec-out screencap -p`).
    func screenshot(serial: String) async throws -> Data
    func push(local: String, remote: String, serial: String) async throws -> String
    /// `adb reverse localabstract:<remote> tcp:<localPort>` — the phone
    /// connects back to a Mac listener through this mapping.
    func reverse(remote: String, localPort: Int, serial: String) async throws -> String
    func removeReverse(remote: String, serial: String) async throws -> String
}

/// Real `adb` runner. Resolves the binary once from `$ADB` or common install
/// paths and never builds a shell string.
struct AdbRunner: AdbRunning {
    enum AdbError: LocalizedError {
        case notFound
        case failed(String)
        case timedOut

        var errorDescription: String? {
            switch self {
            case .notFound:
                return "adb not found — install platform-tools or set $ADB"
            case .failed(let output):
                return output.isEmpty ? "adb failed" : output
            case .timedOut:
                return "adb timed out — device stopped responding"
            }
        }
    }

    private let executable: String?
    var hasExecutable: Bool { executable != nil }

    init() {
        executable = Self.resolveAdb()
    }

    func pair(endpoint: Endpoint, code: String) async throws -> String {
        let output = try await run(["pair", endpoint.address, code], timeout: 15)
        if output.localizedCaseInsensitiveContains("failed") {
            throw AdbError.failed(output)
        }
        return output
    }

    func connect(to endpoint: Endpoint) async throws -> String {
        let connected = await getConnectedEndpoints()
        if connected.contains(endpoint) {
            if await isReady(serial: endpoint.address) {
                return "already connected to \(endpoint.address)"
            }
            // `adb devices` can still list a transport that went offline.
            // Drop it so the connect below builds a fresh one.
            _ = try? await run(["disconnect", endpoint.address])
        }

        for existing in connected where existing.ip == endpoint.ip && existing != endpoint {
            _ = try? await run(["disconnect", existing.address])
        }

        var output: String
        do {
            output = try await run(["connect", endpoint.address], timeout: 5)
        } catch AdbError.timedOut {
            throw AdbError.failed("Cannot reach \(endpoint.address) — ensure phone & Mac are on the same Wi-Fi")
        }

        if output.contains("No route to host"), await Self.tcpReachable(host: endpoint.ip, port: endpoint.port) {
            // The phone answers TCP but the adb daemon still holds a dead
            // route. That is the daemon, not the phone. Restart it once and
            // retry. A phone that is truly unreachable never reaches this.
            _ = try? await run(["kill-server"], timeout: 8)
            do {
                output = try await run(["connect", endpoint.address], timeout: 8)
            } catch AdbError.timedOut {
                throw AdbError.failed("Cannot reach \(endpoint.address) — ensure phone & Mac are on the same Wi-Fi")
            }
        }

        if output.localizedCaseInsensitiveContains("Connection refused") {
            throw AdbError.failed("Wireless ADB refused the connection")
        }

        if Self.isConnectionFailure(output) || output.contains("timed out") {
            throw AdbError.failed("Cannot reach \(endpoint.address) — ensure phone & Mac are on the same Wi-Fi")
        }

        guard await isReady(serial: endpoint.address) else {
            _ = try? await run(["disconnect", endpoint.address])
            throw AdbError.failed("ADB connected to \(endpoint.address), but device is not ready")
        }

        return output
    }

    func isReady(serial: String) async -> Bool {
        guard let state = try? await run(["-s", serial, "get-state"], timeout: 3) else {
            return false
        }
        return state.trimmingCharacters(in: .whitespacesAndNewlines) == "device"
    }

    /// Bounded TCP probe used to tell a stale adb route from an absent phone.
    private static func tcpReachable(host: String, port: Int, timeout: TimeInterval = 1.5) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let latch = RunLatch()
        let queue = DispatchQueue(label: "adb.tcp.probe")
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if latch.finish() { continuation.resume(returning: true) }
                    connection.cancel()
                case .failed, .cancelled:
                    if latch.finish() { continuation.resume(returning: false) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                if latch.finish() { continuation.resume(returning: false) }
                connection.cancel()
            }
        }
    }

    func disconnect(_ endpoint: Endpoint) async throws -> String {
        try await run(["disconnect", endpoint.address])
    }

    func killServer() async {
        _ = try? await run(["kill-server"], timeout: 8)
    }

    func killServerSync() {
        killServerSync(timeout: 3)
    }

    private func killServerSync(timeout: TimeInterval) {
        guard let executable else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["kill-server"]
        process.environment = Self.adbEnvironment()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        guard (try? process.run()) != nil else { return }
        // Quit must not block on a wedged daemon; the daemon is a child of the
        // app's adb client, so killing the client is enough to stop waiting.
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    // MARK: - Setup

    func listDevices() async -> [AdbDevice] {
        // The first call can start the adb daemon; give it room before the
        // wizard treats an empty list as no phone.
        guard let output = try? await run(["devices", "-l"], timeout: 8) else { return [] }
        return AdbDevice.parse(output)
    }

    /// Reads a transport-independent identifier from the phone (`ro.serialno`,
    /// `ro.boot.serialno`, or `android_id`) so IP/port changes don't duplicate
    /// the phone in the registry.
    func hardwareIdentifier(serial: String) async -> String? {
        for prop in ["ro.serialno", "ro.boot.serialno"] {
            if let value = try? await run(["-s", serial, "shell", "getprop", prop], timeout: 5) {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if Self.isValidHardwareSerial(trimmed) {
                    return trimmed
                }
            }
        }
        if let androidId = try? await run(
            ["-s", serial, "shell", "settings", "get", "secure", "android_id"],
            timeout: 5
        ) {
            let trimmed = androidId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.lowercased() != "null" {
                return "android:\(trimmed)"
            }
        }
        return nil
    }

    private static func isValidHardwareSerial(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        return lower != "unknown" && lower != "0123456789abcdef"
    }

    func isPackageInstalled(_ package: String, serial: String) async -> Bool {
        guard let output = try? await run(["-s", serial, "shell", "pm", "path", package], timeout: 10) else {
            return false
        }
        return output.contains("package:")
    }

    func installApp(atPath path: String, serial: String) async throws -> String {
        try await run(["-s", serial, "install", "-r", "-g", path], timeout: 180)
    }

    func uninstallApp(_ package: String, serial: String) async throws -> String {
        try await run(["-s", serial, "uninstall", package], timeout: 60)
    }

    func shell(_ command: [String], serial: String) async throws -> String {
        try await run(["-s", serial, "shell"] + command, timeout: 20)
    }

    func screenshot(serial: String) async throws -> Data {
        try await runData(["-s", serial, "exec-out", "screencap", "-p"], timeout: 15)
    }

    func push(local: String, remote: String, serial: String) async throws -> String {
        try await run(["-s", serial, "push", local, remote], timeout: 30)
    }

    func reverse(remote: String, localPort: Int, serial: String) async throws -> String {
        try await run(["-s", serial, "reverse", "localabstract:\(remote)", "tcp:\(localPort)"])
    }

    func removeReverse(remote: String, serial: String) async throws -> String {
        try await run(["-s", serial, "reverse", "--remove", "localabstract:\(remote)"])
    }

    func getConnectedEndpoints() async -> [Endpoint] {
        guard let output = try? await run(["devices"]) else { return [] }
        return Self.parseEndpoints(from: output)
    }

    func isServerRunning() async -> Bool {
        let port = Int(ProcessInfo.processInfo.environment["ANDROID_ADB_SERVER_PORT"] ?? "") ?? 5037
        return await Self.tcpReachable(host: "127.0.0.1", port: port, timeout: 0.25)
    }

    func trackDevices(onChange: @escaping @Sendable ([Endpoint]) -> Void) -> Task<Void, Never> {
        let exec = executable
        return Task.detached(priority: .utility) {
            guard let exec else { return }
            while !Task.isCancelled {
                let process = Process()
                let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: exec)
                process.arguments = ["track-devices"]
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice

                process.environment = Self.adbEnvironment()

                do {
                    try process.run()
                } catch {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    continue
                }

                let handle = pipe.fileHandleForReading
                while !Task.isCancelled {
                    guard let header = Self.readExact(4, from: handle),
                          let hex = String(data: header, encoding: .ascii),
                          let length = Int(hex, radix: 16)
                    else { break }

                    let payload: String
                    if length == 0 {
                        payload = ""
                    } else if let body = Self.readExact(length, from: handle) {
                        payload = String(decoding: body, as: UTF8.self)
                    } else {
                        break
                    }
                    onChange(Self.parseEndpoints(from: payload))
                }

                if process.isRunning {
                    process.terminate()
                }
                if !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
    }

    private static func isConnectionFailure(_ output: String) -> Bool {
        output.contains("failed to connect")
            || output.contains("No route to host")
    }

    private static func parseEndpoints(from output: String) -> [Endpoint] {
        var result: [Endpoint] = []
        for line in output.components(separatedBy: "\n") {
            let parts = line.trimmingCharacters(in: .whitespaces)
                .split(whereSeparator: { $0.isWhitespace })
            guard parts.count >= 2, parts[1] == "device",
                  let ep = Endpoint(address: String(parts[0]))
            else { continue }
            result.append(ep)
        }
        return result
    }

    private static func readExact(_ count: Int, from handle: FileHandle) -> Data? {
        var out = Data()
        out.reserveCapacity(count)
        while out.count < count {
            guard let chunk = try? handle.read(upToCount: count - out.count), !chunk.isEmpty else {
                return nil
            }
            out.append(chunk)
        }
        return out
    }

    private final class RunLatch: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false

        func finish() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if finished { return false }
            finished = true
            return true
        }
    }

    private func run(_ arguments: [String], timeout: TimeInterval = 10) async throws -> String {
        let data = try await runData(arguments, timeout: timeout)
        return String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func runData(
        _ arguments: [String], timeout: TimeInterval = 10
    ) async throws -> Data {
        guard let executable else { throw AdbError.notFound }

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            let outPipe = Pipe()
            let errPipe = Pipe()
            let latch = RunLatch()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = outPipe
            process.standardError = errPipe

            process.environment = Self.adbEnvironment()

            // Drain stdout and stderr concurrently while the process runs so
            // payloads larger than the 64 KB pipe buffer (e.g. screencap PNGs)
            // never deadlock waiting for terminationHandler.
            let readGroup = DispatchGroup()
            var stdoutData = Data()
            var stderrData = Data()

            process.terminationHandler = { process in
                readGroup.notify(queue: .global(qos: .userInitiated)) {
                    guard latch.finish() else { return }
                    if process.terminationStatus == 0 {
                        continuation.resume(returning: stdoutData)
                    } else {
                        let output = String(
                            decoding: stderrData.isEmpty ? stdoutData : stderrData, as: UTF8.self)
                        continuation.resume(
                            throwing: AdbError.failed(Self.humanReadableOutput(output)))
                    }
                }
            }

            // Enter before `process.run()` so a fast exit cannot trigger
            // `readGroup.notify` while the group count is still 0.
            readGroup.enter()
            readGroup.enter()

            do {
                try process.run()
            } catch {
                readGroup.leave()
                readGroup.leave()
                if latch.finish() {
                    continuation.resume(throwing: error)
                }
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                stdoutData = outPipe.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }
            DispatchQueue.global(qos: .userInitiated).async {
                stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard latch.finish() else { return }
                if process.isRunning { process.terminate() }
                continuation.resume(throwing: AdbError.timedOut)
            }
        }
    }

    private static func adbEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["ADB_MDNS_OPENSCREEN"] = "0"
        environment["TMPDIR"] = "/tmp"
        environment["TMP"] = "/tmp"
        environment["TEMP"] = "/tmp"
        return environment
    }

    private static func humanReadableOutput(_ output: String) -> String {
        let lower = output.lowercased()
        if lower.contains("daemon not running")
            || lower.contains("failed to start daemon")
            || lower.contains("cannot connect to daemon")
            || lower.contains("adb.501.log") {
            return "ADB server could not start on this Mac"
        }
        if lower.contains("no route to host") {
            return "Cannot reach the phone — make sure phone and Mac are on the same Wi-Fi"
        }
        if lower.contains("connection refused") {
            return "Wireless ADB refused the connection"
        }
        if lower.contains("timed out") {
            return "The phone did not answer in time"
        }
        return output.isEmpty ? "ADB failed" : output
    }

    private static func resolveAdb() -> String? {
        var candidates: [String] = []
        if let override = ProcessInfo.processInfo.environment["ADB"] { candidates.append(override) }
        candidates += [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "/opt/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

extension AdbRunning {
    func isServerRunning() async -> Bool { false }

    /// Installed `versionCode` for `package`, or nil when absent/unreadable.
    /// One `dumpsys package` roundtrip answers both present-check and version.
    func installedVersionCode(_ package: String, serial: String) async -> Int64? {
        guard let output = try? await shell(["dumpsys", "package", package], serial: serial)
        else { return nil }
        return Self.versionCode(in: output)
    }

    /// SHA-256 of the installed base APK, or nil when the path/hash is
    /// unreadable. Used only to confirm a same-versionCode APK is the same build.
    func installedAPKSHA256(_ package: String, serial: String) async -> String? {
        guard let paths = try? await shell(["pm", "path", package], serial: serial),
              let line = paths.split(whereSeparator: \.isNewline)
                  .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                  .first(where: { $0.hasPrefix("package:") })
        else { return nil }
        let apkPath = String(line.dropFirst("package:".count))
        guard !apkPath.isEmpty,
              let output = try? await shell(["sha256sum", apkPath], serial: serial),
              let digest = output.split(whereSeparator: \.isWhitespace).first,
              digest.count == 64
        else { return nil }
        let value = String(digest).lowercased()
        return value.allSatisfy(\.isHexDigit) ? value : nil
    }

    /// First `versionCode=<n>` token in `dumpsys package` output.
    static func versionCode(in dumpsysOutput: String) -> Int64? {
        for line in dumpsysOutput.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("versionCode=") else { continue }
            let digits = trimmed.dropFirst("versionCode=".count)
                .prefix { $0.isNumber }
            return Int64(digits)
        }
        return nil
    }

    /// Grants runtime permissions, usage access, and starts the phone service
    /// with a short balanced beacon burst in a single `adb shell` roundtrip.
    /// Returns short names of any permissions that failed.
    func grantAppAccess(serial: String) async -> [String] {
        var commands = SetupConfig.runtimePermissions.map { permission in
            let short = permission.replacingOccurrences(of: "android.permission.", with: "")
            return "pm grant \(SetupConfig.package) \(permission) >/dev/null 2>&1 || echo FAIL:\(short)"
        }
        commands.append(
            "appops set \(SetupConfig.package) GET_USAGE_STATS allow >/dev/null 2>&1 || echo \"FAIL:Usage access\""
        )
        commands.append(
            "appops set \(SetupConfig.package) SYSTEM_ALERT_WINDOW allow >/dev/null 2>&1 || echo \"FAIL:Display over other apps\""
        )
        commands.append(
            "appops set \(SetupConfig.package) MANAGE_EXTERNAL_STORAGE allow >/dev/null 2>&1 || echo \"FAIL:All files access\""
        )
        commands.append(
            "cmd notification allow_listener \(SetupConfig.notifListener) >/dev/null 2>&1 || echo \"FAIL:Notification access\""
        )
        let shizukuManagerChecks = SetupConfig.shizukuManagerPackages
            .map { "pm list packages \($0) 2>/dev/null | grep -q \($0)" }
            .joined(separator: " || ")
        commands.append(
            "if \(shizukuManagerChecks); "
            + "then input keyevent 224 >/dev/null 2>&1; "
            + "am start-foreground-service -n \(SetupConfig.serviceComponent) --ez request_shizuku true --ez fast_advertise true >/dev/null 2>&1; "
            + "else am start-foreground-service -n \(SetupConfig.serviceComponent) --ez fast_advertise true >/dev/null 2>&1; fi"
        )
        let script = commands.joined(separator: "; ")
        guard let output = try? await shell([script], serial: serial) else {
            return SetupConfig.runtimePermissions.map {
                $0.replacingOccurrences(of: "android.permission.", with: "")
            } + ["Usage access", "Display over other apps"]
        }
        return output
            .components(separatedBy: .newlines)
            .compactMap { line in
                guard line.hasPrefix("FAIL:") else { return nil }
                return String(line.dropFirst("FAIL:".count))
            }
    }
}
