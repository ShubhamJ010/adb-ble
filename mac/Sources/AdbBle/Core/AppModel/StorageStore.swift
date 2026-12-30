import Foundation
import Observation

@Observable
final class StorageStore {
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
}
