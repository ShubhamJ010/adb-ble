import Foundation
import Observation

enum SetupConnectMethod: String, CaseIterable, Identifiable {
    case usb = "USB"
    case wireless = "Wireless"

    var id: String { rawValue }
}
