import AdbBleControl
import Foundation
import Observation

@Observable
final class ControlStore: SettingsAccessing {
    struct Dependencies {
        let settings: AppModelSettingsStore
        let ble: BleLink
        let link: () -> LinkStore?
        let device: () -> DeviceStore?
        let storage: () -> StorageStore?
        let transfer: () -> TransferStore?
        let onDemand: () -> OnDemandStore?
        let notifications: () -> NotificationStore?
        let media: () -> MediaStore?
        let stream: () -> StreamStore?
        let caffeinate: () -> CaffeinateStore?
        let events: () -> EventStore?
        let setup: () -> SetupCoordinator?
        let folderSyncSession: () -> FolderSyncSessionStore?
        let log: (String) -> Void
    }

    /// Replay window for `--idempotency-key`. Past this a retry re-executes.
    static let idempotencyTTL: TimeInterval = 600
    static let idempotencyCapacity = 128

    /// Cadence of the `control.sock` health check while agent control is on.
    /// Wake/activation ensures heal at lifecycle boundaries; this covers an
    /// unlink while the app sits awake, which neither trigger observes.
    static let ensureInterval: TimeInterval = 30

    @ObservationIgnored var controlServer: ControlServer?
    @ObservationIgnored var controlEnsureTimerWork: DispatchWorkItem?
    @ObservationIgnored var controlIdempotencyCache: [String: ControlIdempotencyEntry] = [:]
    @ObservationIgnored var screenLockedProvider: () -> Bool = AppModel.defaultScreenLockedCheck
    @ObservationIgnored var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var settings: AppModelSettingsStore { dependencies!.settings }
    var ble: BleLink { dependencies!.ble }
    var link: LinkStore { dependencies!.link()! }
    var device: DeviceStore { dependencies!.device()! }
    var storage: StorageStore { dependencies!.storage()! }
    var transferStore: TransferStore { dependencies!.transfer()! }
    var onDemand: OnDemandStore { dependencies!.onDemand()! }
    var notifications: NotificationStore { dependencies!.notifications()! }
    var media: MediaStore { dependencies!.media()! }
    var stream: StreamStore { dependencies!.stream()! }
    var caffeinate: CaffeinateStore { dependencies!.caffeinate()! }
    var events: EventStore { dependencies!.events()! }
    var setup: SetupCoordinator { dependencies!.setup()! }
    var folderSyncSession: FolderSyncSessionStore { dependencies!.folderSyncSession()! }

    func appendLog(_ text: String) {
        dependencies?.log(text)
    }
}
