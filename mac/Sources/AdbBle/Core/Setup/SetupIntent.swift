import Foundation
import Observation

enum SetupIntent: Equatable {
    case addPhone
    case update
    case reinstall

    var installTitle: String {
        switch self {
        case .addPhone: return "Install ADB BLE"
        case .update: return "Update ADB BLE"
        case .reinstall: return "Reinstall ADB BLE"
        }
    }

    var installAction: String {
        switch self {
        case .addPhone: return "Install over ADB"
        case .update: return "Update Android app"
        case .reinstall: return "Reinstall Android app"
        }
    }

    var doneTitle: String {
        switch self {
        case .addPhone: return "Ready"
        case .update: return "Updated"
        case .reinstall: return "Set up again"
        }
    }

    /// Only already-paired phones can wake wireless ADB over Bluetooth during Connect.
    var usesBluetoothInConnect: Bool {
        self != .addPhone
    }

    var cliValue: String {
        switch self {
        case .addPhone: return "add"
        case .update: return "update"
        case .reinstall: return "reinstall"
        }
    }

    init?(cliValue: String) {
        switch cliValue {
        case "add": self = .addPhone
        case "update": self = .update
        case "reinstall": self = .reinstall
        default: return nil
        }
    }
}
