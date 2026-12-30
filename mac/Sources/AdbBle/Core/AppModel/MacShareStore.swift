import Foundation
import Network
import Observation

@Observable
final class MacShareStore {
    var macSharePublicURL: String?
    var macShareLastError: String?
    @ObservationIgnored var macShareServer: WebDavServer?
    @ObservationIgnored var macShareStarting = false
    @ObservationIgnored var macShareBindIP: String?
    @ObservationIgnored var macShareLastPushedHost: String?
    @ObservationIgnored let macSharePathMonitor = NWPathMonitor()
    @ObservationIgnored var macShareEpoch = 0
    @ObservationIgnored let macShareGate = MacShareGate()
}
