import Foundation
import Observation

/// Live folder-sync session state. Rule persistence stays in `FolderSyncStore`.
@Observable
final class FolderSyncSessionStore: SettingsAccessing {
    struct Dependencies {
        let settings: AppModelSettingsStore
        let link: LinkStore
        let storage: StorageStore
        let fsClient: () async throws -> PhoneFs
        let canonicalPhonePath: (PhoneFs, String) async -> (path: String, name: String)
        let log: (String) -> Void
    }

    var folderSyncRules: [FolderSyncRule] = FolderSyncStore.load()
    var activeFolderSyncId: String?
    var folderSyncBatch: FolderSyncBatch?
    @ObservationIgnored var folderSyncWakeTask: Task<Void, Never>?
    @ObservationIgnored var folderSyncConnectTask: Task<Void, Never>?
    @ObservationIgnored var folderSyncBatchTask: Task<Void, Never>?
    @ObservationIgnored var folderSyncBannerTask: Task<Void, Never>?
    @ObservationIgnored var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var settings: AppModelSettingsStore { dependencies!.settings }
    var link: LinkStore { dependencies!.link }
    var storage: StorageStore { dependencies!.storage }

    func appendLog(_ text: String) {
        dependencies?.log(text)
    }
}
