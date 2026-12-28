import AppKit
import Foundation

/// Mac keyboard -> Android, scrcpy UHID mode (`scrcpy -K`): keys are sent
/// as real HID boot-keyboard reports over the control socket's UHID
/// channel, so Android sees a physical keyboard — with
/// `show_ime_with_hard_keyboard=0` the soft keyboard stays hidden.
/// (The inject-keycode channel is virtual-device and does not trigger
/// Android's hide-IME-on-hard-key path.)
enum MirrorKeyboard {
    /// Report descriptor of a standard 8-byte boot keyboard:
    /// modifier byte, reserved byte, six key slots. Reports are sent on
    /// every key change (`uhidInput`), like scrcpy's native UHID mode.
    static let hidReportDescriptor: [UInt8] = [
        0x05, 0x01, // Usage Page (Generic Desktop)
        0x09, 0x06, // Usage (Keyboard)
        0xA1, 0x01, // Collection (Application)
        0x05, 0x07, //   Usage Page (Key Codes)
        0x19, 0xE0, //   Usage Minimum (224)
        0x29, 0xE7, //   Usage Maximum (231)
        0x15, 0x00, //   Logical Minimum (0)
        0x25, 0x01, //   Logical Maximum (1)
        0x75, 0x01, //   Report Size (1)
        0x95, 0x08, //   Report Count (8)
        0x81, 0x02, //   Input (Data, Variable, Absolute)  ; modifiers
        0x95, 0x01, //   Report Count (1)
        0x75, 0x08, //   Report Size (8)
        0x81, 0x01, //   Input (Constant)                 ; reserved
        0x95, 0x05, //   Report Count (5)
        0x75, 0x01, //   Report Size (1)
        0x05, 0x08, //   Usage Page (LEDs)
        0x19, 0x01, //   Usage Minimum (1)
        0x29, 0x05, //   Usage Maximum (5)
        0x91, 0x02, //   Output (Data, Variable, Absolute) ; LEDs
        0x95, 0x01, //   Report Count (1)
        0x75, 0x03, //   Report Size (3)
        0x91, 0x01, //   Output (Constant)                 ; LED padding
        0x95, 0x06, //   Report Count (6)
        0x75, 0x08, //   Report Size (8)
        0x15, 0x00, //   Logical Minimum (0)
        0x25, 0x65, //   Logical Maximum (101)
        0x05, 0x07, //   Usage Page (Key Codes)
        0x19, 0x00, //   Usage Minimum (0)
        0x29, 0x65, //   Usage Maximum (101)
        0x81, 0x00, //   Input (Data, Array)               ; key slots
        0xC0, // End Collection
    ]

    /// Mac + numpad Enter. Plain = Android ENTER (send/submit signal);
    /// Shift+Enter commits a newline instead (session handles that path).
    static func isEnterKey(_ macKeyCode: UInt16) -> Bool {
        macKeyCode == 0x24 || macKeyCode == 0x4C
    }

    /// Mac modifier key codes carry no key slot — only the modifier byte.
    /// macOS reports them as flagsChanged, never keyDown. Caps Lock (57)
    /// is a slot key (usage 57), not a modifier bit.
    static func isModifierKey(_ macKeyCode: UInt16) -> Bool {
        [54, 55, 56, 58, 59, 60, 61, 62].contains(macKeyCode)
    }

    /// HID modifier byte from Mac flags (left variants: flags carry no
    /// left/right distinction for held modifiers).
    static func modifierByte(from flags: NSEvent.ModifierFlags) -> UInt8 {
        var byte: UInt8 = 0
        if flags.contains(.control) { byte |= 0x01 }
        if flags.contains(.shift) { byte |= 0x02 }
        if flags.contains(.option) { byte |= 0x04 }
        if flags.contains(.command) { byte |= 0x08 }
        return byte
    }

    /// Mac keys that become Ctrl shortcuts under ⌘: A/Z/X/C/V (select-all,
    /// undo, cut, copy, paste) and back/forward delete (erase word).
    /// Android apps expect Ctrl, not Meta, for these.
    static let commandShortcutKeys: Set<UInt16> = [0x00, 0x06, 0x07, 0x08, 0x09, 0x33, 0x75]

    /// Modifier byte for one key event. ⌘ shortcuts swap Meta->Ctrl;
    /// ⌘arrows strip Meta (they become Home/End instead). Enter follows
    /// Mac chat semantics in every app: plain/⌘Enter sends the Ctrl+Enter
    /// editor-action signal, Shift+Enter sends plain Enter (newline in
    /// multiline fields). Verified on device: WhatsApp sends on
    /// Ctrl/Shift+Enter, newlines on plain Enter.
    static func modifierByte(from flags: NSEvent.ModifierFlags, for macKeyCode: UInt16) -> UInt8 {
        if isEnterKey(macKeyCode) {
            return flags.contains(.shift) ? 0 : 0x01
        }
        var byte = modifierByte(from: flags)
        guard flags.contains(.command) else { return byte }
        if commandShortcutKeys.contains(macKeyCode) {
            byte = (byte & ~0x08) | 0x01
        } else if [0x7B, 0x7C, 0x7D, 0x7E].contains(macKeyCode) {
            byte &= ~0x08
        }
        return byte
    }

    /// 8-byte boot-keyboard report: modifier byte, reserved, six slots.
    static func hidReport(modifierByte: UInt8, usages: [UInt8]) -> [UInt8] {
        var report: [UInt8] = [modifierByte, 0]
        report.append(contentsOf: usages.prefix(6))
        while report.count < 8 { report.append(0) }
        return report
    }

    /// macOS virtual key code -> HID keyboard usage ID. Nil for keys with
    /// no phone equivalent (media keys, Help, ...). Under ⌘, arrows become
    /// Home/End usages (Mac line/document start/end).
    private static let hidUsageByMacKey: [UInt16: UInt8] = [
        0x7B: 80,
        0x7E: 82,
        0x7C: 79,
        0x7D: 81,
        0x00: 4,
        0x0B: 5,
        0x08: 6,
        0x02: 7,
        0x0E: 8,
        0x03: 9,
        0x05: 10,
        0x04: 11,
        0x22: 12,
        0x26: 13,
        0x28: 14,
        0x25: 15,
        0x2E: 16,
        0x2D: 17,
        0x1F: 18,
        0x23: 19,
        0x0C: 20,
        0x0F: 21,
        0x01: 22,
        0x11: 23,
        0x20: 24,
        0x09: 25,
        0x0D: 26,
        0x07: 27,
        0x10: 28,
        0x06: 29,
        0x12: 30,
        0x13: 31,
        0x14: 32,
        0x15: 33,
        0x17: 34,
        0x16: 35,
        0x1A: 36,
        0x1C: 37,
        0x19: 38,
        0x1D: 39,
        0x24: 40,
        0x4C: 40,
        0x35: 41,
        0x33: 42,
        0x30: 43,
        0x31: 44,
        0x1B: 45,
        0x18: 46,
        0x1E: 47,
        0x21: 48,
        0x2A: 49,
        0x29: 51,
        0x27: 52,
        0x32: 53,
        0x2B: 54,
        0x2F: 55,
        0x2C: 56,
        0x39: 57,
        0x7A: 58,
        0x78: 59,
        0x63: 60,
        0x76: 61,
        0x60: 62,
        0x61: 63,
        0x62: 64,
        0x64: 65,
        0x65: 66,
        0x6D: 67,
        0x67: 68,
        0x6F: 69,
        0x73: 74,
        0x74: 75,
        0x75: 76,
        0x77: 77,
        0x79: 78
    ]

    static func hidUsage(for macKeyCode: UInt16, commandHeld: Bool) -> UInt8? {
        if commandHeld {
            switch macKeyCode {
            case 0x7B, 0x7E: return 74 // ⌘Left/Up -> Home
            case 0x7C, 0x7D: return 77 // ⌘Right/Down -> End
            default: break
            }
        }
        return hidUsageByMacKey[macKeyCode]
    }
}
