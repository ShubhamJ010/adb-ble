import Foundation

/// A wireless ADB endpoint discovered over BLE.
///
/// Single source of truth for encoding and presenting `ip:port`;
/// the Android `BleAdbServer.buildPayload(ip:port:)` mirrors this layout.
struct Endpoint: Equatable, Hashable {
    let ip: String
    let port: Int

    /// `192.168.1.42:5555`, the form `adb connect` expects.
    var address: String { "\(ip):\(port)" }

    /// True when the phone reported a usable endpoint (ADB wireless is on).
    var isUsable: Bool { port > 0 && ip != "0.0.0.0" }
    /// True when wireless ADB port is active.
    var hasAdb: Bool { port > 0 && ip != "0.0.0.0" }
    /// True when device IP has been discovered over BLE, even if ADB port is 0.
    var isDiscovered: Bool { !ip.isEmpty && ip != "0.0.0.0" }

    init(ip: String, port: Int) {
        self.ip = ip
        self.port = port
    }

    /// Parses `ip:port` string format.
    init?(address: String) {
        let parts = address.split(separator: ":")
        guard parts.count == 2, let port = Int(parts[1]) else { return nil }
        self.init(ip: String(parts[0]), port: port)
    }

    /// Decodes `<4-byte IPv4><2-byte big-endian port>` from BLE service data.
    init?(payload: Data) {
        guard payload.count >= 6 else { return nil }
        let bytes = [UInt8](payload.prefix(6))
        self.init(
            ip: "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])",
            port: Int(bytes[4]) << 8 | Int(bytes[5])
        )
    }
}
