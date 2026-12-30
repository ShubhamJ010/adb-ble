import Foundation

enum FsError: LocalizedError {
    case needsPermission
    case unreachable(String)
    case failed(Int)

    var errorDescription: String? {
        switch self {
        case .needsPermission:
            return "Grant “All files access” to ADB BLE on the Android, then mount again"
        case .unreachable(let detail):
            return "Android file server did not answer — keep the Android on this Wi-Fi (\(detail))"
        case .failed(let code):
            return "Android storage request failed (HTTP \(code))"
        }
    }
}
