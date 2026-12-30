import Foundation
import Observation

@Observable
final class OnDemandStore {
    var phoneUpdateState: PhoneUpdateState = .idle
    var isOnDemandAdbBusy = false
    var pendingUpdateKey: String?
}
