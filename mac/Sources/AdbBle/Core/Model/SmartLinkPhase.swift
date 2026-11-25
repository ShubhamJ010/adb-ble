import SwiftUI

/// Lifecycle of the always-on BLE link (only meaningful when Smart Always-On is enabled).
enum SmartLinkPhase: Equatable {
    case off
    case connected
    case reconnecting
    case sleeping
}
