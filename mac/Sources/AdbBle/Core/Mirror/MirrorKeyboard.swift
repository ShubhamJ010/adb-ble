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
    static func hidUsage(for macKeyCode: UInt16, commandHeld: Bool) -> UInt8? {
        if commandHeld {
            switch macKeyCode {
            case 0x7B, 0x7E: return 74 // ⌘Left/Up -> Home
            case 0x7C, 0x7D: return 77 // ⌘Right/Down -> End
            default: break
            }
        }
        switch macKeyCode {
        // Letters.
        case 0x00: return 4 // A
        case 0x0B: return 5 // B
        case 0x08: return 6 // C
        case 0x02: return 7 // D
        case 0x0E: return 8 // E
        case 0x03: return 9 // F
        case 0x05: return 10 // G
        case 0x04: return 11 // H
        case 0x22: return 12 // I
        case 0x26: return 13 // J
        case 0x28: return 14 // K
        case 0x25: return 15 // L
        case 0x2E: return 16 // M
        case 0x2D: return 17 // N
        case 0x1F: return 18 // O
        case 0x23: return 19 // P
        case 0x0C: return 20 // Q
        case 0x0F: return 21 // R
        case 0x01: return 22 // S
        case 0x11: return 23 // T
        case 0x20: return 24 // U
        case 0x09: return 25 // V
        case 0x0D: return 26 // W
        case 0x07: return 27 // X
        case 0x10: return 28 // Y
        case 0x06: return 29 // Z
        // Digits.
        case 0x12: return 30 // 1
        case 0x13: return 31 // 2
        case 0x14: return 32 // 3
        case 0x15: return 33 // 4
        case 0x17: return 34 // 5
        case 0x16: return 35 // 6
        case 0x1A: return 36 // 7
        case 0x1C: return 37 // 8
        case 0x19: return 38 // 9
        case 0x1D: return 39 // 0
        // Editing.
        case 0x24, 0x4C: return 40 // Return, numpad Enter
        case 0x35: return 41 // Escape
        case 0x33: return 42 // Delete (backspace)
        case 0x30: return 43 // Tab
        case 0x31: return 44 // Space
        // Punctuation.
        case 0x1B: return 45 // -
        case 0x18: return 46 // =
        case 0x1E: return 47 // [
        case 0x21: return 48 // ]
        case 0x2A: return 49 // backslash
        case 0x29: return 51 // ;
        case 0x27: return 52 // '
        case 0x32: return 53 // `
        case 0x2B: return 54 // ,
        case 0x2F: return 55 // .
        case 0x2C: return 56 // /
        case 0x39: return 57 // Caps Lock
        // Function keys.
        case 0x7A: return 58 // F1
        case 0x78: return 59 // F2
        case 0x63: return 60 // F3
        case 0x76: return 61 // F4
        case 0x60: return 62 // F5
        case 0x61: return 63 // F6
        case 0x62: return 64 // F7
        case 0x64: return 65 // F8
        case 0x65: return 66 // F9
        case 0x6D: return 67 // F10
        case 0x67: return 68 // F11
        case 0x6F: return 69 // F12
        // Navigation.
        case 0x73: return 74 // Home
        case 0x74: return 75 // Page up
        case 0x75: return 76 // Forward delete
        case 0x77: return 77 // End
        case 0x79: return 78 // Page down
        case 0x7C: return 79 // Right
        case 0x7B: return 80 // Left
        case 0x7D: return 81 // Down
        case 0x7E: return 82 // Up
        default: return nil
        }
    }
}
