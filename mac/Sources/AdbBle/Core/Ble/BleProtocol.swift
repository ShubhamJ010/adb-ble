import CoreBluetooth

/// Wire protocol shared with the Android app.
///
/// The Android passively advertises an `ADB0` connectable beacon while disconnected.
/// The Mac central scans for `ADB0`, connects to GATT service
/// `ADBB0000-CB00-4400-8000-ADB0CB000001`, and resolves IP/port over `CB04`:
/// - `…CB01…`: latest Android clipboard envelope (read, notify)
/// - `…CB03…`: write clipboard to Android (write)
/// Delta history sync runs over HTTP/L2CAP (`GET /clip/history`).
enum BleProtocol {
    /// Android -> Mac beacon (scanned service UUID).
    static let response = CBUUID(string: "ADB0")
    /// Default time to wait for the Android's beacon.
    static let defaultTimeout: TimeInterval = 8

    // MARK: - Clipboard GATT Protocol

    /// Clipboard Service UUID.
    static let clipboardService = CBUUID(string: "ADBB0000-CB00-4400-8000-ADB0CB000001")
    /// Latest clipboard characteristic (Read, Notify).
    static let charClipLatest   = CBUUID(string: "ADBB0000-CB01-4400-8000-ADB0CB000001")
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

    // MARK: - CB04 Opcodes

    /// Mac proves it knows the pair token written over ADB during setup.
    /// Payload is this opcode followed by the raw token bytes.
    static let adbOpPair: UInt8 = 0x07
    /// Mac asks the Android to open (or wake) its storage file server (ADR-007).
    /// The Android answers on CB04 with the same opcode, port, IPv4 and token.
    static let fsOpStart: UInt8 = 0x08
    /// Mac asks the Android to close the storage file server now.
    static let fsOpStop: UInt8 = 0x09
    /// Mac asks whether a Share Sheet batch waits (ADR-008). The Android answers
    /// on CB04 with `[0x0A][count]` and pushes the same frame when it changes.
    static let shareOpManifest: UInt8 = 0x0A
    /// Mac asks the Android to install an APK already on the phone (the
    /// transfer layer just PUT it under `/Download`): payload is the opcode
    /// followed by the `/sdcard`-relative UTF-8 path. The Android replies on
    /// CB04 with `[0x0B][0x00]` or `[0x0B][0x01][UTF-8 error]`.
    static let installOpApk: UInt8 = 0x0B

    // MARK: - CB06 Command Opcodes

    /// Mac sends its computer name once per GATT connection after discovery.
    static let notifOpMacName: UInt8 = 0x17
    /// Mac offers a LAN HTTP stream of a local video file (body: url/title/pos/mime).
    static let streamOpOffer: UInt8 = 0x18
    /// Mac withdraws a stream offer (untapped auto-offer cancelled / stopped).
    static let streamOpCancel: UInt8 = 0x19
    /// Mac media state mirror to phone (body: track/artist/playing/pos/dur/ts, or clear).
    static let macMediaOpState: UInt8 = 0x1A
    /// Mac sends its phone→Mac WebDAV endpoint ({ip, port, user, pass}) so the
    /// phone can offer one-tap copy into a third-party file manager.
    static let notifOpMacShare: UInt8 = 0x1B
    /// Mac tapped a forwarded notification banner (body: nk); phone fires
    /// the notification's content intent (e.g. opens the chat).
    static let notifOpTap: UInt8 = 0x1C
    /// Phone -> Mac frame: transport command for the Mac media mirror.
    static let macMediaCmdFrame: UInt8 = 0x0E
    /// Phone -> Mac frame: user opened the stream offer (stop resume-cancel).
    static let streamOpenedFrame: UInt8 = 0x0F
    /// Phone -> Mac frame: generic event bridge emit (body: {t, d?}).
    static let eventFrame: UInt8 = 0x10
    /// Mac -> Phone command: generic event bridge broadcast (body: {t, d?}).
    static let eventOpSend: UInt8 = 0x1D
}
