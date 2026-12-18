import Foundation

/// Installs and starts the recommended Shizuku fork (thedjchi) over ADB.
/// Shizuku gives AdbBle shell-level access for wireless ADB wake; BLE works
/// without it.
enum ShizukuInstaller {
    static let package = "moe.shizuku.privileged.api"
    static let permission = "moe.shizuku.manager.permission.API_V23"
    static let forkName = "thedjchi"
    static let forkPageURL = URL(string: "https://github.com/thedjchi/Shizuku/releases/latest")!
    static let apiURL = URL(string: "https://api.github.com/repos/thedjchi/Shizuku/releases/latest")!
    static let fallbackAPKURL = URL(
        string: "https://github.com/thedjchi/Shizuku/releases/latest/download/shizuku-v13.7.0-thedjchi.apk"
    )!

    /// Remote shell script for Shizuku v13.6+ (from the release notes). The
    /// starter path contains a per-install folder, so resolve it from `pm path`.
    static let startScript = "pm_path=$(pm path moe.shizuku.privileged.api) && apk_path=${pm_path#package:} && $(dirname \"$apk_path\")/lib/*/libshizuku.so --apk=\"$apk_path\""

    struct Download: Equatable {
        let path: String
        let version: String
    }

    enum InstallError: LocalizedError {
        case lookupFailed
        case noAPK
        case downloadFailed

        var errorDescription: String? {
            switch self {
            case .lookupFailed: return "GitHub release lookup failed"
            case .noAPK: return "No APK in the latest Shizuku release"
            case .downloadFailed: return "APK download failed"
            }
        }
    }

    /// Downloads the latest thedjchi fork APK into the cache folder.
    static func downloadLatestAPK(session: URLSession = .shared) async throws -> Download {
        var version = "latest"
        var apkURL = fallbackAPKURL
        if let release = try? await fetchLatestRelease(session: session) {
            version = release.tag
            apkURL = release.apkURL
        }
        let (temp, response) = try await session.download(from: apkURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw InstallError.downloadFailed
        }
        let dest = try cacheDirectory()
            .appendingPathComponent("shizuku-\(version.replacingOccurrences(of: "/", with: "-")).apk")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: temp, to: dest)
        return Download(path: dest.path, version: version)
    }

    private static func fetchLatestRelease(session: URLSession) async throws -> (tag: String, apkURL: URL) {
        var request = URLRequest(url: apiURL)
        request.setValue("AdbBle", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw InstallError.lookupFailed
        }
        let release = try JSONDecoder().decode(ShizukuRelease.self, from: data)
        guard let asset = release.assets.first(where: { $0.name.lowercased().hasSuffix(".apk") }),
              let url = URL(string: asset.browserDownloadURL),
              url.scheme == "https",
              let host = url.host?.lowercased(),
              host == "github.com" || host.hasSuffix(".githubusercontent.com") else {
            throw InstallError.noAPK
        }
        return (release.tagName, url)
    }

    private static func cacheDirectory() throws -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Shizuku", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

}

private struct ShizukuRelease: Decodable {
    let tagName: String
    let assets: [ShizukuAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
    }
}

private struct ShizukuAsset: Decodable {
    let name: String
    let browserDownloadURL: String

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
    }
}

/// Result of installing/starting Shizuku, shaped for the control socket JSON.
struct ShizukuSetupResult: Codable, Equatable {
    let installed: Bool
    let alreadyInstalled: Bool
    let started: Bool
    let version: String
    let message: String
    let next: [String]
}

struct ShizukuSetupOutcome: Equatable {
    let ok: Bool
    let code: String?
    let message: String
    let next: [String]
    let result: ShizukuSetupResult?

    static func failure(code: String, message: String, next: [String] = []) -> ShizukuSetupOutcome {
        ShizukuSetupOutcome(ok: false, code: code, message: message, next: next, result: nil)
    }
}
