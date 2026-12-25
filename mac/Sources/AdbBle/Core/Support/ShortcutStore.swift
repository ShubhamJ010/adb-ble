import AppKit
import Carbon.HIToolbox
import Foundation
import Observation

/// One global key combination: a Carbon virtual key code and Carbon modifier
/// flags (`cmdKey`, `optionKey`, `controlKey`, `shiftKey`), ready for
/// `RegisterEventHotKey`.
struct ShortcutChord: Codable, Equatable, Hashable {
    let keyCode: UInt32
    let modifiers: UInt32

    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// ⌃⌥⇧⌘ order, then the key label.
    var display: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + Self.keyLabel(for: keyCode)
    }

    var hasModifier: Bool {
        modifiers & UInt32(cmdKey | optionKey | controlKey | shiftKey) != 0
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var carbon: UInt32 = 0
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.option) { carbon |= UInt32(optionKey) }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        return carbon
    }

    static func keyLabel(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Escape: return "Esc"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Grave: return "`"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default: return "Key \(keyCode)"
        }
    }
}

/// Every global shortcut the background menu bar process registers.
enum ShortcutAction: String, CaseIterable, Identifiable {
    case menuBarPane
    case mirror
    case stream
    case notifications
    case mount
    case widgets
    case clipboard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .menuBarPane: return "Open Menu Bar"
        case .mirror: return "Mirror / Pocket"
        case .stream: return "Stream Video"
        case .notifications: return "Notifications"
        case .mount: return "Mount Storage"
        case .widgets: return "Widgets"
        case .clipboard: return "Clipboard History"
        }
    }

    var subtitle: String {
        switch self {
        case .menuBarPane:
            return "Show or hide the menu bar pane"
        case .mirror:
            return "Open the mirror or toggle pocket"
        case .stream:
            return "Stream the Mac video to the phone"
        case .notifications:
            return "Open notifications"
        case .mount:
            return "Mount or eject phone storage"
        case .widgets:
            return "Show active widgets and notices"
        case .clipboard:
            return "Open the clipboard panel"
        }
    }

    var defaultChord: ShortcutChord {
        let modifiers = UInt32(cmdKey | controlKey)
        switch self {
        case .menuBarPane: return ShortcutChord(keyCode: UInt32(kVK_ANSI_B), modifiers: modifiers)
        case .mirror: return ShortcutChord(keyCode: UInt32(kVK_ANSI_C), modifiers: modifiers)
        case .stream: return ShortcutChord(keyCode: UInt32(kVK_ANSI_S), modifiers: modifiers)
        case .notifications: return ShortcutChord(keyCode: UInt32(kVK_ANSI_N), modifiers: modifiers)
        case .mount: return ShortcutChord(keyCode: UInt32(kVK_ANSI_M), modifiers: modifiers)
        case .widgets: return ShortcutChord(keyCode: UInt32(kVK_ANSI_W), modifiers: modifiers)
        case .clipboard: return ShortcutChord(keyCode: UInt32(kVK_ANSI_V), modifiers: modifiers)
        }
    }
}

/// Shared, observable shortcut store. UserDefaults is the single source of
/// truth; the Settings window and the background process share one instance,
/// so an edit re-registers Carbon hotkeys immediately through `revision`.
@Observable
final class ShortcutStore {
    private static let storageKey = "shortcuts.v1"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var overrides: [String: ShortcutChord]
    /// Bumped on every change, including recording state.
    private(set) var revision = 0
    /// True while a recorder field is capturing keys; global hotkeys pause so
    /// the pressed combination reaches the recorder instead of firing.
    var isRecording = false {
        didSet {
            guard oldValue != isRecording else { return }
            revision &+= 1
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: ShortcutChord].self, from: data) {
            overrides = decoded
        } else {
            overrides = [:]
        }
    }

    func chord(for action: ShortcutAction) -> ShortcutChord {
        overrides[action.rawValue] ?? action.defaultChord
    }

    func isDefault(_ action: ShortcutAction) -> Bool {
        overrides[action.rawValue] == nil
    }

    func set(_ chord: ShortcutChord?, for action: ShortcutAction) {
        if let chord, chord != action.defaultChord {
            overrides[action.rawValue] = chord
        } else {
            overrides.removeValue(forKey: action.rawValue)
        }
        persist()
        revision &+= 1
    }

    func reset(_ action: ShortcutAction) {
        guard overrides.removeValue(forKey: action.rawValue) != nil else { return }
        persist()
        revision &+= 1
    }

    func resetAll() {
        guard !overrides.isEmpty else { return }
        overrides.removeAll()
        persist()
        revision &+= 1
    }

    func conflictingActions(with chord: ShortcutChord, excluding action: ShortcutAction) -> [ShortcutAction] {
        ShortcutAction.allCases.filter { $0 != action && self.chord(for: $0) == chord }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(overrides) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
