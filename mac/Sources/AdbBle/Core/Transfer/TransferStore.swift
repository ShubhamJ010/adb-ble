import Foundation
import Observation

@Observable
final class TransferStore: SettingsAccessing {
    struct Dependencies {
        let settings: AppModelSettingsStore
        let ble: BleLink
        let adb: AdbRunning
        let link: () -> LinkStore?
        let storage: () -> StorageStore?
        let device: () -> DeviceStore?
        let log: (String) -> Void
    }

    static let batchAdjectives = [
        "amber", "brisk", "calm", "clever", "coral", "crisp", "dusky", "eager",
        "fleet", "gentle", "golden", "hazel", "ivory", "jolly", "lunar", "mellow",
        "misty", "nimble", "opal", "placid", "quick", "quiet", "rapid", "rosy",
        "sable", "silent", "silver", "sunny", "swift", "tidy", "velvet", "witty"
    ]

    static let batchNouns = [
        "atlas", "beacon", "cedar", "comet", "cove", "delta", "ember", "falcon",
        "fern", "glade", "harbor", "heron", "island", "juniper", "kite", "lagoon",
        "lantern", "maple", "marble", "meadow", "nebula", "otter", "pebble", "pine",
        "quartz", "raven", "river", "sparrow", "summit", "thunder", "willow", "zephyr"
    ]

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

    @ObservationIgnored var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var settings: AppModelSettingsStore { dependencies!.settings }
    var ble: BleLink { dependencies!.ble }
    var adb: AdbRunning { dependencies!.adb }
    var link: LinkStore { dependencies!.link()! }
    var storage: StorageStore { dependencies!.storage()! }
    var device: DeviceStore { dependencies!.device()! }

    func appendLog(_ text: String) {
        dependencies?.log(text)
    }
}
