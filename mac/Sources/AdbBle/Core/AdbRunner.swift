import Foundation

/// Runs `adb connect` / `adb disconnect` for a discovered endpoint.
protocol AdbRunning {
    func connect(to endpoint: Endpoint) async throws -> String
    func disconnect(_ endpoint: Endpoint) async throws -> String
    func isDeviceConnected(endpoint: Endpoint) async -> Bool
    func getConnectedEndpoints() async -> [Endpoint]
    func fetchDeviceName(endpoint: Endpoint) async -> String?
}

/// Real `adb` runner. Resolves the binary once from `$ADB` or common install
/// paths and never builds a shell string.
struct AdbRunner: AdbRunning {
    enum AdbError: LocalizedError {
        case notFound
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notFound:
                return "adb not found — install platform-tools or set $ADB"
            case .failed(let output):
                return output.isEmpty ? "adb failed" : output
            }
        }
    }

    private let executable: String?

    init() {
        executable = Self.resolveAdb()
    }

    func connect(to endpoint: Endpoint) async throws -> String {
        // 1. Check existing connected devices
        if let devicesOutput = try? await run(["devices"]) {
            let lines = devicesOutput.components(separatedBy: "\n")
            var isAlreadyConnected = false

            for line in lines {
                let parts = line.trimmingCharacters(in: .whitespaces)
                    .split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 2 {
                    let devName = String(parts[0])
                    let devState = String(parts[1])
                    if devName == endpoint.address && devState == "device" {
                        isAlreadyConnected = true
                        break
                    }
                }
            }

            if isAlreadyConnected {
                return "already connected to \(endpoint.address)"
            }

            // Disconnect any stale sockets for the same IP with a different port
            for line in lines {
                let parts = line.trimmingCharacters(in: .whitespaces)
                    .split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 2 {
                    let devName = String(parts[0])
                    if devName.hasPrefix("\(endpoint.ip):") && devName != endpoint.address {
                        _ = try? await run(["disconnect", devName])
                    }
                }
            }
        }

        // 2. Initial connection attempt
        var output = try await run(["connect", endpoint.address])

        // 3. Self-heal: detect stale daemon socket failure ("No route to host" / "failed to connect")
        if output.contains("failed to connect") || output.contains("No route to host") || output.contains("Connection refused") {
            _ = try? await run(["kill-server"])
            try? await Task.sleep(nanoseconds: 500_000_000)
            output = try await run(["connect", endpoint.address])
        }

        // 4. Validate output string (adb connect exits 0 even on connection errors)
        if output.contains("failed to connect") || output.contains("No route to host") {
            throw AdbError.failed(output)
        }

        return output
    }

    func disconnect(_ endpoint: Endpoint) async throws -> String {
        try await run(["disconnect", endpoint.address])
    }

    func isDeviceConnected(endpoint: Endpoint) async -> Bool {
        guard let output = try? await run(["devices"]) else { return false }
        let lines = output.components(separatedBy: "\n")
        for line in lines {
            let parts = line.trimmingCharacters(in: .whitespaces)
                .split(whereSeparator: { $0.isWhitespace })
            if parts.count >= 2 {
                let devName = String(parts[0])
                let devState = String(parts[1])
                if devName == endpoint.address && devState == "device" {
                    return true
                }
            }
        }
        return false
    }

    func getConnectedEndpoints() async -> [Endpoint] {
        guard let output = try? await run(["devices"]) else { return [] }
        var result: [Endpoint] = []
        let lines = output.components(separatedBy: "\n")
        for line in lines {
            let parts = line.trimmingCharacters(in: .whitespaces)
                .split(whereSeparator: { $0.isWhitespace })
            if parts.count >= 2 {
                let devName = String(parts[0])
                let devState = String(parts[1])
                if devState == "device", let ep = Endpoint(address: devName) {
                    result.append(ep)
                }
            }
        }
        return result
    }

    func fetchDeviceName(endpoint: Endpoint) async -> String? {
        if let output = try? await run(["-s", endpoint.address, "shell", "settings get global device_name"]) {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed != "null" {
                return trimmed
            }
        }
        if let model = try? await run(["-s", endpoint.address, "shell", "getprop ro.product.model"]) {
            let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed != "null" {
                return trimmed
            }
        }
        return nil
    }

    private func run(_ arguments: [String]) async throws -> String {
        guard let executable else { throw AdbError.notFound }

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = pipe

            var environment = ProcessInfo.processInfo.environment
            environment["ADB_MDNS_OPENSCREEN"] = "0"
            process.environment = environment

            process.terminationHandler = { process in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let output = String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if process.terminationStatus == 0 {
                    continuation.resume(returning: output)
                } else {
                    continuation.resume(throwing: AdbError.failed(output))
                }
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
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
