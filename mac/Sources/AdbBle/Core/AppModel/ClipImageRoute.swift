import AppKit
import CryptoKit
import Foundation

enum ClipImageRoute: Equatable {
    case http(ip: String, port: Int)
    case l2cap(psm: UInt16)

    var label: String {
        switch self {
        case .http: "Wi-Fi"
        case .l2cap: "BLE L2CAP"
        }
    }
}
