import Foundation

/// One device line from `adb devices -l`.
struct AdbDevice: Identifiable, Equatable, Hashable {
    let serial: String
    var model: String?
    var state: String
    /// Stable hardware identifier read over ADB (`ro.serialno` or `android_id`),
    /// independent of Wi-Fi IP, wireless port, or USB vs Wi-Fi transport.
    var hardwareId: String?

    var id: String { serial }

    /// Host/serial fallback when no hardware ID has been read over ADB.
    /// Wireless serials look like `192.168.1.80:40475` whose port changes on
    /// every ADB restart, so stripping the port collapses port-only changes.
    static func identity(forSerial serial: String) -> String {
        guard let colon = serial.lastIndex(of: ":"),
              Int(serial[serial.index(after: colon)...]) != nil
        else { return serial }
        let host = String(serial[..<colon])
        return host.isEmpty ? serial : host
    }

    /// Registry key for this phone: hardware ID when available, else host/serial.
    var identity: String {
        if let hardwareId, !hardwareId.isEmpty {
            return hardwareId
        }
        return Self.identity(forSerial: serial)
    }

    /// `device` is the only state that accepts installs and shell commands.
    var isReady: Bool { state == "device" }
    var needsApproval: Bool { state == "unauthorized" }
    var isOffline: Bool { state == "offline" }

    /// `SM_G973F` becomes `SM G973F` for the setup card.
    var displayName: String {
        let raw = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return serial }
        return raw.replacingOccurrences(of: "_", with: " ")
    }

    /// Parses the plain `adb devices -l` text output.
    static func parse(_ output: String) -> [AdbDevice] {
        output.components(separatedBy: .newlines).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("List of devices"),
                  !trimmed.hasPrefix("*")
            else { return nil }

            let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { return nil }

            var model: String?
            for field in parts.dropFirst(2) where field.hasPrefix("model:") {
                model = String(field.dropFirst("model:".count))
            }
            return AdbDevice(serial: parts[0], model: model, state: parts[1])
        }
    }
}
