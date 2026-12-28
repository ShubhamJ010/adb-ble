import Foundation
import Observation

struct SetupCLIOutcome: Equatable {
    let ok: Bool
    let code: String?
    let message: String
    let next: [String]
    let result: SetupCLIResult?

    static func failure(code: String, message: String, next: [String] = []) -> SetupCLIOutcome {
        SetupCLIOutcome(ok: false, code: code, message: message, next: next, result: nil)
    }
}
