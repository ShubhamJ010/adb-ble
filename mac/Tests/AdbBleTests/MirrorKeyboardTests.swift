import AppKit
import XCTest
@testable import AdbBle

/// Mac -> HID translation (native scrcpy UHID mode): B regression, ⌘
/// shortcuts become Ctrl-bit reports, ⌘arrows become Home/End usages,
/// Enter = send usage, wire format locked to scrcpy-server 5.0.1.
final class MirrorKeyboardTests: XCTestCase {
    /// Regression: Mac B (0x0B) used to map to Q's code on the keycode path.
    func testBUsageIsBNotQ() {
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x0B, commandHeld: false), 5) // B
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x0C, commandHeld: false), 20) // Q
    }

    /// Regression: brackets were swapped on the old path.
    func testBrackets() {
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x1E, commandHeld: false), 47) // [
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x21, commandHeld: false), 48) // ]
    }

    func testModifierByteFromFlags() {
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: []), 0)
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: [.shift]), 0x02)
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: [.control]), 0x01)
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: [.option]), 0x04)
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: [.command]), 0x08)
    }

    func testCommandShortcutsSwapMetaForCtrl() {
        // ⌘C/V/X/A/Z and ⌘⌫: Ctrl bit set, Meta bit cleared.
        for code: UInt16 in [0x08, 0x09, 0x07, 0x00, 0x06, 0x33, 0x75] {
            XCTAssertEqual(
                MirrorKeyboard.modifierByte(from: [.command], for: code), 0x01, "code \(code)")
        }
        // ⇧⌘Z (redo) keeps Shift alongside Ctrl.
        XCTAssertEqual(
            MirrorKeyboard.modifierByte(from: [.command, .shift], for: 0x06), 0x03)
        // Unmapped ⌘-letter keeps Meta (types nothing on the phone).
        XCTAssertEqual(
            MirrorKeyboard.modifierByte(from: [.command], for: 0x0C), 0x08)
        // Without ⌘, a physical Ctrl+C is already Ctrl.
        XCTAssertEqual(
            MirrorKeyboard.modifierByte(from: [.control], for: 0x08), 0x01)
    }

    func testCommandArrowsBecomeHomeEnd() {
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x7B, commandHeld: true), 74) // ⌘← Home
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x7E, commandHeld: true), 74) // ⌘↑ Home
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x7C, commandHeld: true), 77) // ⌘→ End
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x7D, commandHeld: true), 77) // ⌘↓ End
        // Plain arrows keep arrow usages.
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x7B, commandHeld: false), 80)
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x7C, commandHeld: false), 79)
        // ⌘arrows strip Meta from the modifier byte (⇧⌘← keeps Shift).
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: [.command], for: 0x7B), 0)
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: [.command, .shift], for: 0x7B), 0x02)
    }

    func testEnterUsages() {
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x24, commandHeld: false), 40)
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 0x4C, commandHeld: false), 40)
        XCTAssertTrue(MirrorKeyboard.isEnterKey(0x24))
        XCTAssertTrue(MirrorKeyboard.isEnterKey(0x4C))
        XCTAssertFalse(MirrorKeyboard.isEnterKey(0x31))
    }

    /// Universal Mac chat semantics at HID level (no per-app gating):
    /// Enter/⌘Enter -> Ctrl bit (editor-action send signal, verified to
    /// send in WhatsApp); Shift+Enter -> plain Enter (newline signal).
    func testEnterModifierByte() {
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: [], for: 0x24), 0x01)
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: [.command], for: 0x24), 0x01)
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: [.control], for: 0x24), 0x01)
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: [.shift], for: 0x24), 0)
        XCTAssertEqual(MirrorKeyboard.modifierByte(from: [.command, .shift], for: 0x4C), 0)
    }

    /// Regression: opening single-app mirror from a notification while the
    /// phone's Keyguard is locked must still send on Enter (virtual display
    /// is never Keyguard); only full-display mirror on locked Keyguard sends
    /// plain Enter (0) to submit PIN/password.
    func testEnterModifierByteRespectsSingleAppVsLockedKeyguard() {
        XCTAssertEqual(
            MirrorSession.enterModifierByte(modifiers: [], isLocked: true, isSingleApp: false), 0)
        XCTAssertEqual(
            MirrorSession.enterModifierByte(modifiers: [], isLocked: true, isSingleApp: true), 0x01)
        XCTAssertEqual(
            MirrorSession.enterModifierByte(modifiers: [.command], isLocked: true, isSingleApp: true), 0x01)
        XCTAssertEqual(
            MirrorSession.enterModifierByte(modifiers: [.shift], isLocked: true, isSingleApp: true), 0)
        XCTAssertEqual(
            MirrorSession.enterModifierByte(modifiers: [], isLocked: false, isSingleApp: false), 0x01)
    }

    func testModifierKeyClassification() {
        XCTAssertTrue(MirrorKeyboard.isModifierKey(56)) // left shift
        XCTAssertTrue(MirrorKeyboard.isModifierKey(55)) // left cmd
        XCTAssertFalse(MirrorKeyboard.isModifierKey(57)) // caps: slot usage 57
        XCTAssertEqual(MirrorKeyboard.hidUsage(for: 57, commandHeld: false), 57)
    }

    func testHidReportLayout() {
        XCTAssertEqual(
            MirrorKeyboard.hidReport(modifierByte: 0x02, usages: [4, 5]),
            [0x02, 0, 4, 5, 0, 0, 0, 0])
        XCTAssertEqual(
            MirrorKeyboard.hidReport(modifierByte: 0, usages: []),
            [0, 0, 0, 0, 0, 0, 0, 0])
        // More than six held keys: boot protocol keeps the first six.
        XCTAssertEqual(
            MirrorKeyboard.hidReport(modifierByte: 0, usages: [4, 5, 6, 7, 8, 9, 10]).count, 8)
    }

    /// Back/Home revival: type=0, action, BE keycode 4/3, repeat 0, meta 0.
    func testSystemKeyWireFormat() {
        XCTAssertEqual(
            [UInt8](ScrcpyControlMessage.keycode(action: 0, keycode: 4, repeatCount: 0, metaState: 0)),
            [0, 0, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(
            [UInt8](ScrcpyControlMessage.keycode(action: 1, keycode: 3, repeatCount: 0, metaState: 0)),
            [0, 1, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0])
    }

    func testUhidInputWireFormat() {
        // type=13, BE u16 id=1, BE u16 len=8, report bytes.
        let data = ScrcpyControlMessage.uhidInput(
            report: MirrorKeyboard.hidReport(modifierByte: 0x02, usages: [4]))
        XCTAssertEqual([UInt8](data), [13, 0, 1, 0, 8, 0x02, 0, 4, 0, 0, 0, 0, 0])
    }
}
