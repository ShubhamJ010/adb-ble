import Foundation

/// Reads the signing certificate of an APK with `apksigner` and returns its
/// SHA-256 digest. The setup flow refuses any build that does not match the
/// pinned release key, so a debug or third-party APK never reaches the phone.
enum ApkSigner {
    enum SignerError: LocalizedError {
        case apksignerMissing
        case javaMissing
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .apksignerMissing:
                return "apksigner was not found. Install Android build-tools or set $ANDROID_HOME."
            case .javaMissing:
                return "No Java runtime found for apksigner. Install a JDK to check APK signatures."
            case .failed(let message):
                return message
            }
        }
    }

    static func certificateDigest(apkURL: URL) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            try readDigest(apkURL: apkURL)
        }.value
    }

    private static func readDigest(apkURL: URL) throws -> String {
        guard let tool = resolveApksigner() else { throw SignerError.apksignerMissing }
        guard let javaBin = resolveJavaBin() else { throw SignerError.javaMissing }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["verify", "--print-certs", apkURL.path]

        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = javaBin + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        environment["JAVA_HOME"] = (javaBin as NSString).deletingLastPathComponent
        process.environment = environment

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
        } catch {
            throw SignerError.failed("apksigner could not run: \(error.localizedDescription)")
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)

        guard process.terminationStatus == 0 else {
            let reason = output.split(separator: "\n").first.map(String.init) ?? "unknown error"
            throw SignerError.failed("This APK is not signed correctly: \(reason)")
        }

        for line in output.components(separatedBy: .newlines)
        where line.contains("certificate SHA-256 digest:") {
            let raw = line.components(separatedBy: "digest:").last ?? ""
            let digest = raw
                .replacingOccurrences(of: ":", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if digest.count == 64 { return digest }
        }
        throw SignerError.failed("This APK has no readable signing certificate.")
    }

    private static func resolveApksigner() -> String? {
        var candidates: [String] = []
        if let override = ProcessInfo.processInfo.environment["APKSIGNER"] {
            candidates.append(override)
        }

        let roots = [
            ProcessInfo.processInfo.environment["ANDROID_HOME"],
            ProcessInfo.processInfo.environment["ANDROID_SDK_ROOT"],
            NSHomeDirectory() + "/Library/Android/sdk",
            "/opt/homebrew/share/android-commandlinetools",
            "/usr/local/share/android-commandlinetools",
        ].compactMap { $0 }

        for root in roots {
            let buildTools = root + "/build-tools"
            let versions = (try? FileManager.default.contentsOfDirectory(atPath: buildTools)) ?? []
            let sorted = versions.sorted {
                $0.compare($1, options: .numeric) == .orderedDescending
            }
            for version in sorted {
                candidates.append(buildTools + "/" + version + "/apksigner")
            }
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/apksigner",
            "/usr/local/bin/apksigner",
        ])
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func resolveJavaBin() -> String? {
        var candidates: [String] = []
        if let home = ProcessInfo.processInfo.environment["JAVA_HOME"] {
            candidates.append(home + "/bin")
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/opt/openjdk/bin",
            "/usr/local/opt/openjdk/bin",
        ])
        if let home = javaHomeFromSystem() {
            candidates.append(home + "/bin")
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0 + "/java") }
    }

    private static func javaHomeFromSystem() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/java_home")
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let path = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }
}
