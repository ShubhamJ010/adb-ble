import Foundation

/// Bearer token for the phone's LAN HTTP endpoints (assets, clip images).
///
/// The phone binds to its Wi-Fi address and rejects unauthenticated requests, so
/// every URLSession call to it has to carry the token learned over BLE.
enum PhoneHttp {
    private static let lock = NSLock()
    private static var token = ""
    /// Per-endpoint HTTP circuit breaker: after 2 transport failures, skip HTTP
    /// for 30s (a silent LAN drop otherwise stalls every asset/clip transfer).
    private static var httpFailures: [String: Int] = [:]
    private static var httpCooldownUntil: [String: Date] = [:]

    /// Token length in characters for the hex token the phone generates.
    static let tokenLength = 32

    /// Idle timeout for phone LAN requests (progressing transfers keep resetting it).
    static let idleTimeout: TimeInterval = 1.5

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

    static func httpKey(ip: String, port: Int) -> String {
        "\(ip):\(port)"
    }

    static func shouldSkipHttp(_ key: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (httpCooldownUntil[key] ?? .distantPast) > now
    }

    /// 2xx and 404 (endpoint alive, asset absent) reset the breaker; transport
    /// errors (nil status) and other statuses (401/5xx…) count as failures, so
    /// a persistently failing endpoint trips the breaker instead of resetting it.
    static func recordHttpStatus(_ key: String, status: Int?, now: Date = Date()) {
        let reachable = status.map { (200...299).contains($0) || $0 == 404 } ?? false
        recordHttp(key, reachable: reachable, now: now)
    }

    static func recordHttp(_ key: String, reachable: Bool, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        if reachable {
            httpFailures[key] = 0
            httpCooldownUntil[key] = nil
            return
        }
        let failures = (httpFailures[key] ?? 0) + 1
        httpFailures[key] = failures
        if failures >= 2 {
            httpCooldownUntil[key] = now.addingTimeInterval(30)
        }
    }

    static func authorize(_ request: inout URLRequest) {
        let value = authToken
        guard !value.isEmpty else { return }
        request.setValue(value, forHTTPHeaderField: "X-Phone-Token")
    }
}
