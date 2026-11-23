import Foundation

/// Runs `adb connect` / `adb disconnect` for a discovered endpoint.
protocol AdbRunning {
    func connect(to endpoint: Endpoint) async throws -> String
    func disconnect(_ endpoint: Endpoint) async throws -> String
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
        try await run(["connect", endpoint.address])
    }

    func disconnect(_ endpoint: Endpoint) async throws -> String {
        try await run(["disconnect", endpoint.address])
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
