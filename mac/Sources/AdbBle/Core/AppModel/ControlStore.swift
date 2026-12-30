import AdbBleControl
import Foundation
import Observation

@Observable
final class ControlStore {
    @ObservationIgnored var controlServer: ControlServer?
    @ObservationIgnored var controlEnsureTimerWork: DispatchWorkItem?
    @ObservationIgnored var controlIdempotencyCache: [String: ControlIdempotencyEntry] = [:]
    @ObservationIgnored var screenLockedProvider: () -> Bool = AppModel.defaultScreenLockedCheck
}
