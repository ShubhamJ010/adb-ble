import CoreBluetooth

/// Wire protocol shared with the Android app.
///
/// The Mac advertises `ADB2` (probe). The phone answers with an `ADB0`
/// service-data beacon carrying the ADB endpoint (see `Endpoint`).
///
/// For clipboard synchronization, the phone hosts GATT service
/// `ADBB0000-CB00-4400-8000-ADB0CB000001`:
/// - `…CB01…`: latest phone clipboard (read, notify)
/// - `…CB02…`: clipboard history ring buffer (read)
/// - `…CB03…`: write clipboard to phone (write)
enum BleProtocol {
    /// Mac -> phone probe (advertised service UUID).
    static let probe = CBUUID(string: "ADB2")
    /// Phone -> Mac response (scanned service UUID).
    static let response = CBUUID(string: "ADB0")
    /// Dynamic local name advertised alongside the probe UUID.
    /// Uses the Mac's computer name (e.g. "Shubham’s MacBook Air"). Legacy
    /// advertising has 31 bytes; flags (3) + UUID list (4) + name overhead (2)
    /// leave 22, and CoreBluetooth drops the name entirely when it overflows,
    /// so this clamps to 20 bytes with margin.
    static var probeName: String {
        let raw = Host.current().localizedName ?? "Mac"
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "Mac" }
        guard clean.utf8.count > 20 else { return clean }
        var name = ""
        for char in clean {
            let next = name + String(char)
            if next.utf8.count > 20 { break }
            name = next
        }
        return name.trimmingCharacters(in: .whitespaces)
    }
    /// Default time to wait for the phone's beacon.
    static let defaultTimeout: TimeInterval = 8

    // MARK: - Clipboard GATT Protocol

    /// Clipboard Service UUID.
    static let clipboardService = CBUUID(string: "ADBB0000-CB00-4400-8000-ADB0CB000001")
    /// Latest clipboard characteristic (Read, Notify).
    static let charClipLatest   = CBUUID(string: "ADBB0000-CB01-4400-8000-ADB0CB000001")
    /// Clipboard history characteristic (Read).
    static let charClipHistory  = CBUUID(string: "ADBB0000-CB02-4400-8000-ADB0CB000001")
    /// Write clipboard characteristic (Write).
    static let charClipWrite    = CBUUID(string: "ADBB0000-CB03-4400-8000-ADB0CB000001")
    /// ADB control & port request characteristic (Write, Notify, Read).
    static let charAdbControl   = CBUUID(string: "ADBB0000-CB04-4400-8000-ADB0CB000001")
    /// Image sync characteristic (Write, Notify, Read).
    static let charClipImage    = CBUUID(string: "ADBB0000-CB05-4400-8000-ADB0CB000001")
    /// Notification forwarding & media/call control characteristic (Write, Notify, Read).
    static let charNotifForward = CBUUID(string: "ADBB0000-CB06-4400-8000-ADB0CB000001")
    /// Device telemetry characteristic (Read, Notify).
    static let charTelemetry    = CBUUID(string: "ADBB0000-CB07-4400-8000-ADB0CB000001")
}
