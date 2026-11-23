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
    /// Local name advertised alongside the probe UUID.
    static let probeName = "ADB_PROBE"
    /// Default time to wait for the phone's beacon.
    static let defaultTimeout: TimeInterval = 8

    // MARK: - Clipboard GATT Protocol

    /// Clipboard Service UUID.
    static let clipboardService = CBUUID(string: "0000CB00-0000-1000-8000-00805F9B34FB")
    /// Latest clipboard characteristic (Read, Notify).
    static let charClipLatest   = CBUUID(string: "0000CB01-0000-1000-8000-00805F9B34FB")
    /// Clipboard history characteristic (Read).
    static let charClipHistory  = CBUUID(string: "0000CB02-0000-1000-8000-00805F9B34FB")
    /// Write clipboard characteristic (Write).
    static let charClipWrite    = CBUUID(string: "0000CB03-0000-1000-8000-00805F9B34FB")
    /// Handover notification characteristic (Write).
    static let charClipNotify   = CBUUID(string: "0000CB04-0000-1000-8000-00805F9B34FB")
}
