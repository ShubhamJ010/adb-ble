import AdbBleControl
import Foundation

struct ControlIdempotencyEntry {
    var response: ControlResponse
    var paramsFingerprint: String
    var storedAt: Date
}
