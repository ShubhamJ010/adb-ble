import AdbBleControl
import Foundation

/// Last phone-reported wireless ADB endpoint. Persisted next to
/// `control.sock` in Application Support — outside the app bundle and the
/// preferences plist — so it survives reinstall/uninstall, quit and reopen.
struct AdbEndpointCache: Codable, Equatable {
    let ip: String
    let port: Int

    var endpoint: Endpoint { Endpoint(ip: ip, port: port) }

    init(_ endpoint: Endpoint) {
        ip = endpoint.ip
        port = endpoint.port
    }

    static var defaultURL: URL {
        ControlSocketConfig.directoryURL.appendingPathComponent("adb-endpoint.json")
    }

    static func load(from url: URL = defaultURL) -> Endpoint? {
        guard let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(AdbEndpointCache.self, from: data),
              cached.endpoint.isUsable
        else { return nil }
        return cached.endpoint
    }

    static func save(_ endpoint: Endpoint, to url: URL = defaultURL) {
        guard endpoint.isUsable,
              let data = try? JSONEncoder().encode(AdbEndpointCache(endpoint))
        else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }
}
