import Foundation

/// Bearer token for the phone's LAN HTTP endpoints (assets, clip images).
///
/// The phone binds to its Wi-Fi address and rejects unauthenticated requests, so
/// every URLSession call to it has to carry the token learned over BLE.
enum PhoneHttp {
    private static let lock = NSLock()
    private static var token = ""

    /// Token length in characters for the hex token the phone generates.
    static let tokenLength = 32

    static func setToken(_ value: String) {
        lock.lock()
        token = value
        lock.unlock()
    }

    static var authToken: String {
        lock.lock()
        defer { lock.unlock() }
        return token
    }

    static func authorize(_ request: inout URLRequest) {
        let value = authToken
        guard !value.isEmpty else { return }
        request.setValue(value, forHTTPHeaderField: "X-Phone-Token")
    }
}
