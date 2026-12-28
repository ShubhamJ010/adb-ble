import Darwin
import Foundation

public struct ControlResponse: Codable, Sendable {
    public let id: String
    public let ok: Bool
    public let result: [String: JSONValue]?
    public let error: ControlError?
    /// Suggested follow-up commands for the agent's likely next step.
    public let next: [String]?
    public let meta: ControlMeta

    public init(id: String, ok: Bool, result: [String: JSONValue]?, error: ControlError?, next: [String]? = nil, meta: ControlMeta) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
        self.next = next
        self.meta = meta
    }

    public static func success(
        id: String,
        method: String,
        result: [String: JSONValue],
        next: [String]? = nil
    ) -> ControlResponse {
        ControlResponse(
            id: id,
            ok: true,
            result: result,
            error: nil,
            next: next,
            meta: ControlMeta(method: method)
        )
    }

    public static func failure(
        id: String,
        method: String,
        code: String,
        message: String,
        exitCode: Int32 = 1,
        retryable: Bool? = nil,
        next: [String]? = nil
    ) -> ControlResponse {
        ControlResponse(
            id: id,
            ok: false,
            result: nil,
            error: ControlError(code: code, message: message, exitCode: exitCode, retryable: retryable),
            next: next,
            meta: ControlMeta(method: method)
        )
    }
}
