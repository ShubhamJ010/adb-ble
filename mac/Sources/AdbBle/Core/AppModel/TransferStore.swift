import Foundation
import Observation

@Observable
final class TransferStore {
    var phoneShares: [PhoneShare] = []
    var phoneShareCount = 0
    var isShareRefreshing = false
    var transfer: TransferState?
    @ObservationIgnored var shareFs: PhoneFs?
    @ObservationIgnored var shareTask: Task<Void, Never>?
    @ObservationIgnored var shareRun: UUID?
    @ObservationIgnored var pendingSendRoot: String?
    @ObservationIgnored var pendingSendBatch: String?
    @ObservationIgnored var pendingSendDest: String?
    @ObservationIgnored var pendingReceive: [PhoneShare] = []
    @ObservationIgnored var pendingReceiveBatch: String?
    @ObservationIgnored var pendingReceiveFolder: URL?
    @ObservationIgnored var pendingReceiveURLs: [URL] = []
    @ObservationIgnored var pendingSendURLs: [URL] = []
    @ObservationIgnored var lastRevealURL: URL?
    @ObservationIgnored var shareStartedAt = Date()
    @ObservationIgnored var shareSlotEmptied = false
    @ObservationIgnored var deferredShareManifest = false
    @ObservationIgnored let transferProgressGate = TransferProgressGate()
}
