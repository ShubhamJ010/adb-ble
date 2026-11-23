import CoreBluetooth

/// Wire protocol shared with the Android app.
///
/// The Mac advertises `ADB2` (probe). The phone answers with an `ADB0`
/// service-data beacon carrying the ADB endpoint (see `Endpoint`).
enum BleProtocol {
    /// Mac -> phone probe (advertised service UUID).
    static let probe = CBUUID(string: "ADB2")
    /// Phone -> Mac response (scanned service UUID).
    static let response = CBUUID(string: "ADB0")
    /// Local name advertised alongside the probe UUID.
    static let probeName = "ADB_PROBE"
    /// Default time to wait for the phone's beacon.
    static let defaultTimeout: TimeInterval = 8
}
