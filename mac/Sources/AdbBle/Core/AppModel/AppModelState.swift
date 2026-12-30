import Foundation
import Observation

@Observable
class AppModelState {
    /// Opens the on-demand Settings window. Set once by the app delegate; nil
    /// in snapshot builds and tests.
    @ObservationIgnored var onOpenSettings: (() -> Void)?

    let ble = BleLink()

    @ObservationIgnored let device = DeviceStore()
    @ObservationIgnored let onDemand = OnDemandStore()
    @ObservationIgnored let storage = StorageStore()
    /// Live folder-sync session state. Rule persistence stays in `FolderSyncStore`.
    @ObservationIgnored let folderSyncSession = FolderSyncSessionStore()
    @ObservationIgnored let media = MediaStore()
    @ObservationIgnored let transferStore = TransferStore()
    @ObservationIgnored let macShare = MacShareStore()
    @ObservationIgnored let control = ControlStore()
    @ObservationIgnored let clipboard = ClipboardStore()
    @ObservationIgnored let notifications = NotificationStore()
    @ObservationIgnored let appList = AppListStore()
}
