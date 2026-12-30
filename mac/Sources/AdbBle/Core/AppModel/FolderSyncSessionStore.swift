import Foundation
import Observation

/// Live folder-sync session state. Rule persistence stays in `FolderSyncStore`.
@Observable
final class FolderSyncSessionStore {
    var folderSyncRules: [FolderSyncRule] = FolderSyncStore.load()
    var activeFolderSyncId: String?
    var folderSyncBatch: FolderSyncBatch?
    @ObservationIgnored var folderSyncWakeTask: Task<Void, Never>?
    @ObservationIgnored var folderSyncConnectTask: Task<Void, Never>?
    @ObservationIgnored var folderSyncBatchTask: Task<Void, Never>?
    @ObservationIgnored var folderSyncBannerTask: Task<Void, Never>?
}
