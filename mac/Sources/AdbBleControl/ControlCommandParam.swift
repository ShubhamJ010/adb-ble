import Darwin
import Foundation

public struct ControlCommandParam: Codable, Sendable {
    public let name: String
    public let type: String
    public let required: Bool
    public let summary: String
    /// Machine-readable constraints (additive; nil = unconstrained/unset).
    public let defaultValue: JSONValue?
    public let minValue: Int?
    public let maxValue: Int?
    public let enumValues: [String]?
    /// True when the handler clamps values above maxValue (and signals
    /// `clamped:true`) instead of rejecting them; false/nil = reject.
    public let clamps: Bool?
    /// Deprecation drift signals (additive; nil = current).
    public let deprecated: Bool?
    public let replacedBy: String?
    public let removedIn: String?

    public init(
        name: String, type: String, required: Bool, summary: String,
        defaultValue: JSONValue? = nil, minValue: Int? = nil, maxValue: Int? = nil,
        enumValues: [String]? = nil, clamps: Bool? = nil,
        deprecated: Bool? = nil, replacedBy: String? = nil, removedIn: String? = nil
    ) {
        self.name = name
        self.type = type
        self.required = required
        self.summary = summary
        self.defaultValue = defaultValue
        self.minValue = minValue
        self.maxValue = maxValue
        self.enumValues = enumValues
        self.clamps = clamps
        self.deprecated = deprecated
        self.replacedBy = replacedBy
        self.removedIn = removedIn
    }
}
