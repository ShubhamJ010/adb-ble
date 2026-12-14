import Foundation

/// One `scrcpy` install the mirror window drives. Keeping the path and the
/// version together means the UI can name the engine it found without a second
/// probe.
struct ScrcpyInstall: Sendable {
    let path: String
    let version: String

    /// The `scrcpy-server` jar beside the Homebrew install
    /// (`<prefix>/share/scrcpy/scrcpy-server`), for the in-window stream
    /// engine. The client binary is usually a symlink into the Cellar and
    /// the jar sits two levels up from the real binary.
    var serverJarPath: String? {
        let realClient = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let jar = realClient
            .deletingLastPathComponent() // bin/
            .deletingLastPathComponent() // Cellar/<name>/<version>/ or prefix/
            .appendingPathComponent("share/scrcpy/scrcpy-server")
        return FileManager.default.fileExists(atPath: jar.path) ? jar.path : nil
    }

    /// The stream parser/wire arguments are verified against scrcpy 5.x
    /// only. An unknown or other-major version must fail loudly — guessing
    /// server arguments (the old `"unknown" -> "5.0.1"` fallback) breaks
    /// silently on any other release.
    var isSupportedVersion: Bool {
        version.split(separator: ".").first.flatMap { Int($0) } == 5
    }

}

/// Finds `scrcpy`. `$SCRCPY` wins, then the usual Mac install paths, so a new
/// package manager only needs one more candidate.
enum ScrcpyLocator {
    /// How long `--version` may take before the probe gives up.
    private static let versionTimeout: DispatchTimeInterval = .seconds(2)

    private static func candidates(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var paths: [String] = []
        if let override = environment["SCRCPY"], !override.isEmpty {
            paths.append((override as NSString).expandingTildeInPath)
        }
        paths.append(contentsOf: [
            "/opt/homebrew/bin/scrcpy",
            "/usr/local/bin/scrcpy",
            "~/.local/bin/scrcpy",
            "/usr/bin/scrcpy",
        ].map { ($0 as NSString).expandingTildeInPath })
        return paths
    }

    static func locate(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> ScrcpyInstall? {
        guard let path = candidates(environment: environment)
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { return nil }
        let version = await version(at: path) ?? "unknown"
        return ScrcpyInstall(path: path, version: version)
    }

    /// First line of `scrcpy --version`, e.g. `5.0.1`. A binary that hangs is
    /// terminated after `versionTimeout`, so a broken install cannot stall the
    /// mirror window.
    private static func version(at path: String) async -> String? {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["--version"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()

            let deadline = DispatchWorkItem {
                guard process.isRunning else { return }
                process.terminate()
                // A binary ignoring SIGTERM must not wedge the continuation.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }

            // Handler before run(): a fast exit must still resume exactly once.
            process.terminationHandler = { _ in
                deadline.cancel()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(decoding: data, as: UTF8.self)
                // First line is "scrcpy 5.0.1 <https://…>": keep only the
                // version token. The URL must not leak into the server
                // command line (the shell would read `<…>` as redirection)
                // or the UI subtitle.
                let line = text.split(separator: "\n").first.map(String.init) ?? ""
                let version = line.split(separator: " ").first {
                    $0.first?.isNumber == true
                }.map(String.init)
                continuation.resume(returning: version)
            }

            do {
                try process.run()
            } catch {
                deadline.cancel()
                continuation.resume(returning: nil)
                return
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + versionTimeout,
                execute: deadline
            )
        }
    }
}
