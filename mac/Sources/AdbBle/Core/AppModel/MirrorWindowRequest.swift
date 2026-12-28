import AdbBleControl
import AppKit
import CoreBluetooth
import CryptoKit
import Foundation
import Network
import Observation

struct MirrorWindowRequest: Equatable {
    let open: Bool
    let targetPackage: String?
}
