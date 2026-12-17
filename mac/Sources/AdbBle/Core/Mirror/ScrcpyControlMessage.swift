import Foundation

/// Wire encoding for the scrcpy-server control socket (verified against
/// scrcpy-server 5.0.1 `ControlMessageReader`):
/// - scroll: `type=3`, BE u32 x, BE u32 y, BE u16 screen width,
///   BE u16 screen height, BE i16 hscroll, BE i16 vscroll, BE u32 buttons
/// - scroll amounts are 1/16 fixed point: the server reads i16/32768*16,
///   so one Android scroll unit is 2048 on the wire
///
/// The server ignores a positional event whose `screen width/height` do not
/// match the decoded video size, so the caller must pass the exact video
/// pixel size.
enum ScrcpyControlMessage {
    static let injectKeycodeType: UInt8 = 0
    static let injectScrollType: UInt8 = 3
    static let injectTouchType: UInt8 = 2
    static let setDisplayPowerType: UInt8 = 10
    static let uhidCreateType: UInt8 = 12
    static let uhidDestroyType: UInt8 = 14
    static let startAppType: UInt8 = 16
    /// SET_CLIPBOARD (9): BE i64 sequence, u8 paste flag,
    /// BE u32 byte length + UTF-8 text (ControlMessageReader.parseSetClipboard).
    static let setClipboardType: UInt8 = 9
    /// Server caps a clipboard message at 256KB total on each direction.
    static let clipboardTextMaxBytes = (1 << 18) - 14

    /// Mac -> phone clipboard. Sequence 0 = SEQUENCE_INVALID (no ACK
    /// requested), as upstream sends for a plain ⌘V sync paste.
    static func setClipboard(text: String, paste: Bool, sequence: Int64 = 0) -> Data {
        var bytes = Array(text.utf8)
        if bytes.count > clipboardTextMaxBytes { bytes = Array(bytes.prefix(clipboardTextMaxBytes)) }
        var data = Data(capacity: 14 + bytes.count)
        data.append(setClipboardType)
        appendBE(sequence, to: &data)
        data.append(paste ? 1 : 0)
        appendBE(UInt32(clamping: bytes.count), to: &data)
        data.append(contentsOf: bytes)
        return data
    }
    /// i16 fixed-point value for one scroll unit.
    static let scrollUnit: Double = 2048

    /// Android `MotionEvent` actions, as the server reads them (u8).
    enum TouchAction: UInt8 {
        case down = 0
        case up = 1
        case move = 2
    }

    /// Any pointer id except -1 is a finger (the server treats -1 as the
    /// mouse, which needs button edge events). A fixed id keeps one drag's
    /// down/move/up in a single Android pointer.
    static let genericFingerPointerId: Int64 = -2
    /// Full pressure as u16 fixed point, for touch down/move.
    static let fullPressure: UInt16 = .max

    /// Set device display power mode (scrcpy `ControlMessageReader.parseSetDisplayPower`):
    /// `type=10`, `mode` u8 (`0` = off, `2` = normal).
    static func setDisplayPower(on: Bool) -> Data {
        Data([setDisplayPowerType, on ? 2 : 0])
    }

    /// Touch message (verified against scrcpy-server 5.0.1
    /// `ControlMessageReader.parseInjectTouchEvent`): `type=2`, action u8,
    /// BE i64 pointer id, position (BE i32 x, BE i32 y, BE u16 screen width,
    /// BE u16 screen height), BE u16 pressure, BE i32 action button, BE i32
    /// buttons.
    static func touch(
        _ action: TouchAction,
        pointerId: Int64 = genericFingerPointerId,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        pressure: UInt16,
        actionButton: Int = 0,
        buttons: Int = 0
    ) -> Data {
        var data = Data(capacity: 32)
        data.append(injectTouchType)
        data.append(action.rawValue)
        appendBE(pointerId, to: &data)
        appendBE(UInt32(clamping: x), to: &data)
        appendBE(UInt32(clamping: y), to: &data)
        appendBE(UInt16(clamping: max(0, width)), to: &data)
        appendBE(UInt16(clamping: max(0, height)), to: &data)
        appendBE(pressure, to: &data)
        appendBE(UInt32(clamping: actionButton), to: &data)
        appendBE(UInt32(clamping: buttons), to: &data)
        return data
    }

    /// Key event (Back/Home only): `type=0`, action u8, BE u32 key code,
    /// BE u32 repeat, BE u32 meta state.
    static func keycode(
        action: UInt8,
        keycode: Int,
        repeatCount: Int = 0,
        metaState: Int32
    ) -> Data {
        var data = Data(capacity: 13)
        data.append(injectKeycodeType)
        data.append(action)
        appendBE(UInt32(clamping: keycode), to: &data)
        appendBE(UInt32(clamping: repeatCount), to: &data)
        appendBE(UInt32(bitPattern: metaState), to: &data)
        return data
    }

    /// UHID create: `type=12`, BE u16 id, BE u16 vendor, BE u16 product,
    /// u8 name length + name, BE u16 descriptor length + descriptor.
    static func uhidCreate(
        id: UInt16 = 1,
        vendorId: UInt16 = 0x0B6C,
        productId: UInt16 = 0x0000,
        name: String,
        descriptor: [UInt8]
    ) -> Data {
        let nameBytes = Array(name.utf8.prefix(255))
        var data = Data(capacity: 12 + nameBytes.count + descriptor.count)
        data.append(uhidCreateType)
        appendBE(id, to: &data)
        appendBE(vendorId, to: &data)
        appendBE(productId, to: &data)
        data.append(UInt8(nameBytes.count))
        data.append(contentsOf: nameBytes)
        appendBE(UInt16(clamping: descriptor.count), to: &data)
        data.append(contentsOf: descriptor)
        return data
    }

    /// UHID destroy: `type=14`, BE u16 id.
    /// UHID input: `type=13`, BE u16 id, BE u16 report length, report
    /// bytes (8-byte boot-keyboard report). Verified against
    /// scrcpy-server 5.0.1 `ControlMessageReader.parseUhidInput`.
    static let uhidInputType: UInt8 = 13

    static func uhidInput(id: UInt16 = 1, report: [UInt8]) -> Data {
        var data = Data(capacity: 5 + report.count)
        data.append(uhidInputType)
        appendBE(id, to: &data)
        appendBE(UInt16(clamping: report.count), to: &data)
        data.append(contentsOf: report)
        return data
    }

    static func uhidDestroy(id: UInt16 = 1) -> Data {
        var data = Data(capacity: 3)
        data.append(uhidDestroyType)
        appendBE(id, to: &data)
        return data
    }

    /// START_APP (16): u8 1-byte length + UTF-8 package name
    /// (ControlMessageReader.parseStartApp -> parseString(1)). The server
    /// starts the app on the virtual display created by `new_display`.
    static func startApp(package: String) -> Data {
        let bytes = Array(package.utf8.prefix(255))
        var data = Data(capacity: 2 + bytes.count)
        data.append(startAppType)
        data.append(UInt8(bytes.count))
        data.append(contentsOf: bytes)
        return data
    }

    static func scroll(
        hScroll: Double,
        vScroll: Double,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        buttons: Int = 0
    ) -> Data {
        var data = Data(capacity: 21)
        data.append(injectScrollType)
        appendBE(UInt32(clamping: x), to: &data)
        appendBE(UInt32(clamping: y), to: &data)
        appendBE(UInt16(clamping: max(0, width)), to: &data)
        appendBE(UInt16(clamping: max(0, height)), to: &data)
        appendBE(fixed(hScroll), to: &data)
        appendBE(fixed(vScroll), to: &data)
        appendBE(UInt32(clamping: buttons), to: &data)
        return data
    }

    /// Scroll unit -> wire fixed point, clamped to the i16 range.
    static func fixed(_ units: Double) -> Int16 {
        let raw = (units * scrollUnit).rounded()
        return Int16(clamping: Int(raw))
    }

    private static func appendBE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}

/// Phone -> Mac device messages on the control socket (DeviceMessageWriter):
/// type 0 clipboard (BE u32 len + UTF-8), type 1 ack (BE i64 sequence),
/// type 2 UHID output (BE u16 id, BE u16 len, bytes). Only clipboard texts
/// surface; acks/output are consumed to keep the stream framed. Unknown
/// types drop the buffer — clipboard loss must never kill a live stream.
struct ScrcpyDeviceMessageParser {
    private var buffer: [UInt8] = []

    mutating func feed(_ data: Data) -> [String] {
        buffer.append(contentsOf: data)
        var texts: [String] = []
        while !buffer.isEmpty {
            switch buffer[0] {
            case 0:
                guard buffer.count >= 5 else { return texts }
                let length = Int(Self.be32(buffer, at: 1))
                guard buffer.count >= 5 + length else { return texts }
                texts.append(String(decoding: buffer[5..<(5 + length)], as: UTF8.self))
                buffer.removeFirst(5 + length)
            case 1:
                guard buffer.count >= 9 else { return texts }
                buffer.removeFirst(9)
            case 2:
                guard buffer.count >= 5 else { return texts }
                let length = Int(Self.be16(buffer, at: 3))
                guard buffer.count >= 5 + length else { return texts }
                buffer.removeFirst(5 + length)
            default:
                buffer.removeAll(keepingCapacity: true)
                return texts
            }
        }
        return texts
    }

    private static func be16(_ data: [UInt8], at offset: Int) -> UInt16 {
        UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    private static func be32(_ data: [UInt8], at offset: Int) -> UInt32 {
        UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16
            | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
    }
}
