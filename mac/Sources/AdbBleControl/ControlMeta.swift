import Darwin
import Foundation

public struct ControlMeta: Codable, Sendable {
    public let schemaVersion: String
    public let method: String
    /// Server-side handler latency; omitted on CLI-local envelopes.
    public let latencyMs: Int?

    public init(schemaVersion: String = ControlSocketConfig.schemaVersion, method: String, latencyMs: Int? = nil) {
        self.schemaVersion = schemaVersion
        self.method = method
        self.latencyMs = latencyMs
    }
}
