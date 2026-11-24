import Foundation

/// Sound profile reported by `settings get global mode_ringer`.
enum RingerMode: String, Sendable {
    case silent
    case vibrate
    case normal
}

/// Composite device telemetry collected in a single `adb shell` roundtrip.
///
/// Bundles battery status, charging state, ringer mode (sound profile), and
/// the number of active notifications, so one process call refreshes the
/// whole Device tab and the menu bar icon.
struct DeviceMetrics: Equatable, Sendable {
    /// Battery level percentage (0–100).
    let batteryPct: Int
    /// Whether the device is plugged in / charging.
    let isCharging: Bool
    /// Current sound profile, or `nil` when the phone did not report one.
    let ringerMode: RingerMode?
    /// Number of active notifications posted on the phone.
    let notificationCount: Int
}

/// Parses the batched telemetry command:
///
/// ```sh
/// dumpsys battery; echo "---ADBBLE_RINGER---"; settings get global mode_ringer;
/// echo "---ADBBLE_NOTIF---"; dumpsys notification --noredact | grep "NotificationRecord("
/// ```
struct DeviceMetricsParser {
    private let ringerDelimiter = "---ADBBLE_RINGER---"
    private let notifDelimiter = "---ADBBLE_NOTIF---"

    func parse(_ stdout: String) -> DeviceMetrics? {
        let sections = stdout.components(separatedBy: ringerDelimiter)
        guard sections.count >= 2 else {
            // No delimiters: still surface battery if that part parsed.
            guard let battery = parseBattery(stdout) else { return nil }
            return DeviceMetrics(
                batteryPct: battery.pct,
                isCharging: battery.charging,
                ringerMode: nil,
                notificationCount: 0
            )
        }

        let rest = sections[1]
        let subSections = rest.components(separatedBy: notifDelimiter)
        let ringerSection = subSections[0]
        let notifSection = subSections.count > 1 ? subSections[1] : ""

        guard let battery = parseBattery(sections[0]) else { return nil }

        // 0 = silent, 1 = vibrate, 2 = normal.
        let ringer: RingerMode?
        switch ringerSection.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "0": ringer = .silent
        case "1": ringer = .vibrate
        case "2": ringer = .normal
        default: ringer = nil
        }

        return DeviceMetrics(
            batteryPct: battery.pct,
            isCharging: battery.charging,
            ringerMode: ringer,
            notificationCount: countNotifications(notifSection)
        )
    }

    /// Parses `dumpsys battery`. `level` is the percentage; charging comes from
    /// the powered flags or `status` (2 = charging, 5 = full).
    private func parseBattery(_ output: String) -> (pct: Int, charging: Bool)? {
        var level: Int?
        var acPowered = false
        var usbPowered = false
        var wirelessPowered = false
        var status: Int?

        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            switch key {
            case "level":            level = Int(value)
            case "AC powered":       acPowered = value == "true"
            case "USB powered":      usbPowered = value == "true"
            case "Wireless powered": wirelessPowered = value == "true"
            case "status":           status = Int(value)
            default:                 break
            }
        }

        guard let level else { return nil }
        // `status` 2 = charging, 5 = full. A plugged-in phone at 100% is not
        // charging, so the power flags alone are not enough.
        let powered = acPowered || usbPowered || wirelessPowered
        let charging = status == 2 || (powered && level < 100)
        return (level, charging)
    }

    /// The bridge's own foreground-service and handover notifications are not
    /// the phone's user-facing alerts.
    private let ownPackage = "pkg=in.sj010.adbble"

    /// Counts posted `NotificationRecord(...)` lines that carry an audible /
    /// visible importance (3 = default, 4 = high, 5 = max).
    private func countNotifications(_ section: String) -> Int {
        var count = 0
        for line in section.split(whereSeparator: \.isNewline) {
            let text = String(line)
            guard text.contains("NotificationRecord("), !text.contains(ownPackage) else { continue }
            if text.contains("importance=3") || text.contains("importance=4") || text.contains("importance=5") {
                count += 1
            }
        }
        return count
    }
}
