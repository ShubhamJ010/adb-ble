import Foundation
import Observation

@Observable
final class StorageStore: SettingsAccessing {
    struct Dependencies {
        let settings: AppModelSettingsStore
        let ble: BleLink
        let link: LinkStore
        let device: DeviceStore
        let activeFolderSyncId: () -> String?
        let log: (String) -> Void
    }

    var isStorageMounted = false
    var isStorageHeadless = false
    var isStorageBusy = false
    var storageMountPath: String?
    var storageError: String?
    var storageInfo: PhoneFs.DeviceInfo?
    var storageRootItems: Int?
    var storageInfoAt: Date?
    var storagePeakDown: Double?
    var storagePeakUp: Double?
    var isStorageRefreshing = false
    var storageSyncFolder: String?
    var storageSyncMulti = false
    var storageSyncDownload = false
    var storageSyncBytes: Int64 = 0
    var storageSyncRate: Double?
    var storageSyncActive = false
    var storageSyncDone = false
    var headlessSyncHistory: [HeadlessSyncRecord] = HeadlessSyncRecord.load()
    @ObservationIgnored var storageServer: WebDavServer?
    @ObservationIgnored var storageHostAlias: LocalBonjourHost?
    @ObservationIgnored var phoneFs: PhoneFs?
    @ObservationIgnored var storagePeakKey: String?
    @ObservationIgnored var storageIdleTimer: Timer?
    @ObservationIgnored var storageLastActivity = Date()
    @ObservationIgnored var storageSyncSettle: Task<Void, Never>?
    @ObservationIgnored var storageHeadlessAccessed = false
    @ObservationIgnored var storageSyncNotifiedComplete = false
    @ObservationIgnored var storageEpoch = 0
    @ObservationIgnored var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var settings: AppModelSettingsStore { dependencies!.settings }
    var ble: BleLink { dependencies!.ble }
    var link: LinkStore { dependencies!.link }
    var device: DeviceStore { dependencies!.device }
    var isStorageServing: Bool { isStorageMounted || isStorageHeadless }

    func appendLog(_ text: String) {
        dependencies?.log(text)
    }
}
