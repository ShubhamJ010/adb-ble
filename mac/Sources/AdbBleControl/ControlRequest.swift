import Darwin
import Foundation

public struct ControlRequest: Codable, Sendable {
    public let id: String
    public let method: String
    public let params: [String: JSONValue]
    /// Validate only (server-side); never execute the mutating action.
    public let dryRun: Bool
    /// share.* only: server waits for the started transfer to settle and
    /// returns its terminal phase instead of a bare `started`.
    public let wait: Bool
    /// Retried mutating calls with the same key replay the stored response
    /// instead of executing twice.
    public let idempotencyKey: String?
    /// Explicit confirmation for destructive methods (enforced server-side).
    public let confirm: Bool

    public init(
        id: String = UUID().uuidString,
        method: String,
        params: [String: JSONValue] = [:],
        dryRun: Bool = false,
        wait: Bool = false,
        idempotencyKey: String? = nil,
        confirm: Bool = false
    ) {
        self.id = id
        self.method = method
        self.params = params
        self.dryRun = dryRun
        self.wait = wait
        self.idempotencyKey = idempotencyKey
        self.confirm = confirm
    }
}
