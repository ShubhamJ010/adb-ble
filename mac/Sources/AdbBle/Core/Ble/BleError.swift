import AppKit
import CoreBluetooth
import Foundation

enum BleError: LocalizedError {
    case bluetoothUnavailable
    case phoneNotFound
    case timeout(String)
    case disconnected
    case serviceNotFound
    case characteristicNotFound
    case writeFailed(String)
    case invalidPayload(String)
    case adbFailed(String)

    var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable:
            return "Bluetooth is not powered on"
        case .phoneNotFound:
            return "Android not found — ensure Bluetooth & AdbBle service active on Android"
        case .timeout(let op):
            return "Timeout during \(op)"
        case .disconnected:
            return "Disconnected from Android GATT server"
        case .serviceNotFound:
            return "Clipboard GATT service (CB00) not found on Android"
        case .characteristicNotFound:
            return "Required clipboard characteristic not found"
        case .writeFailed(let msg):
            return "Failed writing clipboard to Android: \(msg)"
        case .invalidPayload(let msg):
            return "Invalid payload from Android: \(msg)"
        case .adbFailed(let msg):
            return msg
        }
    }
}
