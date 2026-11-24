import CoreBluetooth

/// Wire protocol shared with the Android app.
///
/// The Mac advertises `ADB2` (probe). The phone answers with an `ADB0`
/// service-data beacon carrying the ADB endpoint (see `Endpoint`).
///
/// For clipboard synchronization, the phone hosts GATT service `CB00`:
/// - `CB01`: latest phone clipboard (read, notify)
/// - `CB02`: clipboard history ring buffer (read)
/// - `CB03`: write clipboard to phone (write)
/// - `CB04`: ask the Android app to post a handover notification (write)
enum BleProtocol {
    /// Mac -> phone probe (advertised service UUID).
    static let probe = CBUUID(string: "ADB2")
    /// Phone -> Mac response (scanned service UUID).
    static let response = CBUUID(string: "ADB0")
    /// Dynamic local name advertised alongside the probe UUID.
    /// Uses the Mac's computer name (e.g. "Shubham’s MacBook Air"), clamped to 24 bytes
    /// to stay safely within BLE advertising packet limits.
    static var probeName: String {
        let raw = Host.current().localizedName ?? "Mac"
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "Mac" }
        if clean.utf8.count <= 24 {
            return clean
        }
        var name = ""
        for char in clean {
            let next = name + String(char)
            if next.utf8.count > 24 { break }
            name = next
        }
        return name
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
}
