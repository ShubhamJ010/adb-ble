import Foundation

/// Live app state mirrored into the wizard, so the setup page and the menu bar
/// never disagree about the link.
struct SetupLinkStatus: Equatable {
    var bluetoothOn = false
    var gattConnected = false
    var reconnecting = false
    var adbReady = false
    var shizukuReady: Bool? = nil
    var endpoint: Endpoint?
    var phoneName: String?

    enum Tone: Equatable {
        case good
        case waiting
        case off
    }

    var linkTone: Tone {
        if !bluetoothOn { return .off }
        return gattConnected ? .good : .waiting
    }

    var linkText: String {
        if !bluetoothOn { return "Bluetooth is off" }
        if gattConnected { return phoneName.map { "Linked to \($0)" } ?? "Linked" }
        return reconnecting ? "Searching for phone" : "Not linked"
    }

    var adbTone: Tone {
        adbReady ? .good : .waiting
    }

    var adbText: String {
        guard adbReady else { return "Not connected" }
        guard let endpoint else { return "Connected" }
        return "Connected · \(endpoint.address)"
    }

    /// The phone is reachable over Bluetooth, so the Mac can ask it to open
    /// its wireless ADB port.
    var canAskForADB: Bool {
        bluetoothOn && gattConnected && !adbReady
    }

    /// No Bluetooth link. The menu bar owns reconnect, so the wizard asks it to
    /// retry instead of starting a second scan.
    var canReconnectLink: Bool {
        bluetoothOn && !gattConnected
    }

    /// Plain explanation for the waiting card.
    var waitingHint: String {
        if !bluetoothOn {
            return "Turn Bluetooth on in macOS System Settings, then check again."
        }
        if !gattConnected {
            return "Keep the phone near this Mac with the ADB BLE app open. The menu bar keeps searching."
        }
        if !adbReady {
            return "The phone is linked. Ask it for its wireless ADB port to continue."
        }
        return "ADB says connected, but the phone does not answer. Refresh the address from the phone."
    }
}
