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

    /// True when `event` matches this chord's key code and ⌃⌥⇧⌘ modifiers
    /// (ignoring Caps Lock, numeric pad, and Fn flags).
    func matches(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        return UInt32(event.keyCode) == keyCode
            && Self.carbonModifiers(from: flags) == modifiers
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

/// Every shortcut active inside the Mirror window. Stored separately from
/// `ShortcutAction` because these are window-local (except `close`, which is
/// also registered as a Carbon hotkey while the mirror is visible).
enum MirrorShortcutAction: String, CaseIterable, Identifiable {
    case pocket
    case restart
    case close
    case home
    case recents
    case shade
    case rotate
    case power
    case screenshot
    case toggleSingleApp
    case volumeUp
    case volumeDown
    case mute

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pocket: return "Pocket Mode"
        case .restart: return "Restart Mirror"
        case .close: return "Close / Pocket"
        case .home: return "Home"
        case .recents: return "Recents"
        case .shade: return "Notification Shade"
        case .rotate: return "Rotate Screen"
        case .power: return "Power"
        case .screenshot: return "Screenshot"
        case .toggleSingleApp: return "Toggle App Mirror"
        case .volumeUp: return "Volume Up"
        case .volumeDown: return "Volume Down"
        case .mute: return "Mute"
        }
    }

    var subtitle: String {
        switch self {
        case .pocket: return "Toggle pocket corner wedge"
        case .restart: return "Restart the active mirror session"
        case .close: return "Close mirror or return to pocket"
        case .home: return "Go to phone Home screen"
        case .recents: return "Open Android app switcher"
        case .shade: return "Toggle shade; press again for quick tiles"
        case .rotate: return "Toggle portrait and landscape"
        case .power: return "Tap to toggle screen, hold for menu"
        case .screenshot: return "Save a PNG of the phone screen"
        case .toggleSingleApp: return "Switch between full and single-app mode"
        case .volumeUp: return "Increase phone volume"
        case .volumeDown: return "Decrease phone volume"
        case .mute: return "Toggle phone mute"
        }
    }

    var defaultChord: ShortcutChord {
        let cmd = UInt32(cmdKey)
        let opt = UInt32(optionKey)
        let ctrlCmd = UInt32(controlKey | cmdKey)
        switch self {
        case .pocket: return ShortcutChord(keyCode: UInt32(kVK_ANSI_P), modifiers: opt)
        case .restart: return ShortcutChord(keyCode: UInt32(kVK_ANSI_R), modifiers: cmd)
        case .close: return ShortcutChord(keyCode: UInt32(kVK_Escape), modifiers: cmd)
        case .home: return ShortcutChord(keyCode: UInt32(kVK_ANSI_W), modifiers: opt)
        case .recents: return ShortcutChord(keyCode: UInt32(kVK_Tab), modifiers: opt)
        case .shade: return ShortcutChord(keyCode: UInt32(kVK_ANSI_E), modifiers: opt)
        case .rotate: return ShortcutChord(keyCode: UInt32(kVK_ANSI_O), modifiers: ctrlCmd)
        case .power: return ShortcutChord(keyCode: UInt32(kVK_ANSI_P), modifiers: ctrlCmd)
        case .screenshot: return ShortcutChord(keyCode: UInt32(kVK_ANSI_S), modifiers: ctrlCmd)
        case .toggleSingleApp: return ShortcutChord(keyCode: UInt32(kVK_ANSI_A), modifiers: ctrlCmd)
        case .volumeUp: return ShortcutChord(keyCode: UInt32(kVK_ANSI_Equal), modifiers: ctrlCmd)
        case .volumeDown: return ShortcutChord(keyCode: UInt32(kVK_ANSI_Minus), modifiers: ctrlCmd)
        case .mute: return ShortcutChord(keyCode: UInt32(kVK_ANSI_0), modifiers: ctrlCmd)
        }
    }
}

/// Identifies either a global shortcut or a mirror-window shortcut for the
/// shared recorder UI.
enum ShortcutTarget: Hashable {
    case global(ShortcutAction)
    case mirror(MirrorShortcutAction)

    var title: String {
        switch self {
        case .global(let action): return action.title
        case .mirror(let action): return action.title
        }
    }

    var subtitle: String {
        switch self {
        case .global(let action): return action.subtitle
        case .mirror(let action): return action.subtitle
        }
    }

    var defaultChord: ShortcutChord {
        switch self {
        case .global(let action): return action.defaultChord
        case .mirror(let action): return action.defaultChord
        }
    }
}

/// Shared, observable shortcut store. UserDefaults is the single source of
/// truth; the Settings window and the background process share one instance,
/// so an edit re-registers Carbon hotkeys immediately through `revision`.
@Observable
final class ShortcutStore {
    private static let storageKey = "shortcuts.v1"
    private static let mirrorStorageKey = "mirrorShortcuts.v1"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var overrides: [String: ShortcutChord]
    @ObservationIgnored private var mirrorOverrides: [String: ShortcutChord]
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
        overrides = Self.load(key: Self.storageKey, from: defaults)
        mirrorOverrides = Self.load(key: Self.mirrorStorageKey, from: defaults)
    }

    func chord(for action: ShortcutAction) -> ShortcutChord {
        overrides[action.rawValue] ?? action.defaultChord
    }

    func isDefault(_ action: ShortcutAction) -> Bool {
        overrides[action.rawValue] == nil
    }

    func set(_ chord: ShortcutChord?, for action: ShortcutAction) {
        updateOverride(
            &overrides, key: action.rawValue, chord: chord,
            defaultChord: action.defaultChord, storageKey: Self.storageKey
        )
    }

    func reset(_ action: ShortcutAction) {
        resetOverride(&overrides, key: action.rawValue, storageKey: Self.storageKey)
    }

    func resetAll() {
        resetAllOverrides(&overrides, storageKey: Self.storageKey)
    }

    func conflictingActions(with chord: ShortcutChord, excluding action: ShortcutAction) -> [ShortcutAction] {
        ShortcutAction.allCases.filter { $0 != action && self.chord(for: $0) == chord }
    }

    func mirrorChord(for action: MirrorShortcutAction) -> ShortcutChord {
        mirrorOverrides[action.rawValue] ?? action.defaultChord
    }

    func isMirrorDefault(_ action: MirrorShortcutAction) -> Bool {
        mirrorOverrides[action.rawValue] == nil
    }

    func setMirror(_ chord: ShortcutChord?, for action: MirrorShortcutAction) {
        updateOverride(
            &mirrorOverrides, key: action.rawValue, chord: chord,
            defaultChord: action.defaultChord, storageKey: Self.mirrorStorageKey
        )
    }

    func resetMirror(_ action: MirrorShortcutAction) {
        resetOverride(&mirrorOverrides, key: action.rawValue, storageKey: Self.mirrorStorageKey)
    }

    func resetAllMirror() {
        resetAllOverrides(&mirrorOverrides, storageKey: Self.mirrorStorageKey)
    }

    func conflictingMirrorActions(
        with chord: ShortcutChord,
        excluding action: MirrorShortcutAction
    ) -> [MirrorShortcutAction] {
        MirrorShortcutAction.allCases.filter { $0 != action && self.mirrorChord(for: $0) == chord }
    }

    func chord(for target: ShortcutTarget) -> ShortcutChord {
        switch target {
        case .global(let action): return chord(for: action)
        case .mirror(let action): return mirrorChord(for: action)
        }
    }

    func isDefault(_ target: ShortcutTarget) -> Bool {
        switch target {
        case .global(let action): return isDefault(action)
        case .mirror(let action): return isMirrorDefault(action)
        }
    }

    func set(_ chord: ShortcutChord?, for target: ShortcutTarget) {
        switch target {
        case .global(let action): set(chord, for: action)
        case .mirror(let action): setMirror(chord, for: action)
        }
    }

    func reset(_ target: ShortcutTarget) {
        switch target {
        case .global(let action): reset(action)
        case .mirror(let action): resetMirror(action)
        }
    }

    func conflictTitles(for target: ShortcutTarget) -> [String] {
        switch target {
        case .global(let action):
            return conflictingActions(with: chord(for: action), excluding: action).map(\.title)
        case .mirror(let action):
            let current = mirrorChord(for: action)
            var titles = conflictingMirrorActions(with: current, excluding: action).map(\.title)
            let fixedMirrorChords: [(ShortcutChord, String)] = [
                (ShortcutChord(keyCode: UInt32(kVK_ANSI_Comma), modifiers: UInt32(cmdKey)), "Quick Settings (fixed)"),
                (ShortcutChord(keyCode: UInt32(kVK_ANSI_Slash), modifiers: UInt32(cmdKey)), "Shortcut Guide (fixed)"),
                (ShortcutChord(keyCode: UInt32(kVK_ANSI_Slash), modifiers: UInt32(cmdKey | shiftKey)),
                 "Shortcut Guide (fixed)"),
                (ShortcutChord(keyCode: UInt32(kVK_ANSI_Q), modifiers: UInt32(cmdKey)), "Quit App (fixed)")
            ]
            for (chord, label) in fixedMirrorChords where chord == current {
                titles.append(label)
            }
            if action == .close {
                let globalConflicts = ShortcutAction.allCases
                    .filter { self.chord(for: $0) == current }
                    .map { "\($0.title) (Global)" }
                titles.append(contentsOf: globalConflicts)
            }
            return titles
        }
    }

    private static func load(key: String, from defaults: UserDefaults) -> [String: ShortcutChord] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: ShortcutChord].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func updateOverride(
        _ map: inout [String: ShortcutChord],
        key: String,
        chord: ShortcutChord?,
        defaultChord: ShortcutChord,
        storageKey: String
    ) {
        if let chord, chord != defaultChord {
            map[key] = chord
        } else {
            map.removeValue(forKey: key)
        }
        persist(map, key: storageKey)
        revision &+= 1
    }

    private func resetOverride(_ map: inout [String: ShortcutChord], key: String, storageKey: String) {
        guard map.removeValue(forKey: key) != nil else { return }
        persist(map, key: storageKey)
        revision &+= 1
    }

    private func resetAllOverrides(_ map: inout [String: ShortcutChord], storageKey: String) {
        guard !map.isEmpty else { return }
        map.removeAll()
        persist(map, key: storageKey)
        revision &+= 1
    }

    private func persist(_ map: [String: ShortcutChord], key: String) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: key)
    }
}
