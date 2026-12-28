import Darwin
import Foundation

public struct ControlCommandDescriptor: Codable, Sendable {
    public let method: String
    public let cli: String
    public let summary: String
    public let mutating: Bool
    /// Destructive methods need explicit `--yes` confirmation (server-enforced).
    public let destructive: Bool
    public let params: [ControlCommandParam]
    public let result: String
    /// Schema version that introduced this method (additive drift signal).
    public let since: String?
    /// True when the phone BLE link must be up (drives the shared
    /// `ble_disconnected` boundary check instead of per-handler copies).
    public let requiresBle: Bool

    public init(
        method: String,
        cli: String,
        summary: String,
        mutating: Bool,
        destructive: Bool = false,
        requiresBle: Bool = false,
        params: [ControlCommandParam] = [],
        result: String,
        since: String? = nil
    ) {
        self.method = method
        self.cli = cli
        self.summary = summary
        self.mutating = mutating
        self.destructive = destructive
        self.requiresBle = requiresBle
        self.params = params
        self.result = result
        self.since = since
    }
}
