import Foundation

extension FolderSyncSessionStore {
    static func locateRclone() -> String? {
        let fm = FileManager.default
        let fixed = [
            "/opt/homebrew/bin/rclone",
            "/usr/local/bin/rclone",
            "/usr/bin/rclone"
        ]
        if let found = fixed.first(where: { fm.isExecutableFile(atPath: $0) }) {
            return found
        }
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
            let candidate = "\(dir)/rclone"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    static func execRclone(
        path: String,
        arguments: [String]
    ) async -> (ok: Bool, exitCode: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let pipe = Pipe()
                let handle = pipe.fileHandleForReading
                process.standardOutput = pipe
                process.standardError = pipe
                let buffer = RollingOutputBuffer(maxBytes: 65_536)
                handle.readabilityHandler = { fh in
                    let chunk = fh.availableData
                    guard !chunk.isEmpty else { return }
                    buffer.append(chunk)
                }
                process.terminationHandler = { proc in
                    handle.readabilityHandler = nil
                    let tail = handle.readDataToEndOfFile()
                    buffer.append(tail)
                    continuation.resume(returning: (proc.terminationStatus == 0, proc.terminationStatus, buffer.string()))
                }
                do {
                    try process.run()
                } catch {
                    handle.readabilityHandler = nil
                    continuation.resume(returning: (false, -1, error.localizedDescription))
                }
            }
        } onCancel: {
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if process.isRunning && pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
    }
}
