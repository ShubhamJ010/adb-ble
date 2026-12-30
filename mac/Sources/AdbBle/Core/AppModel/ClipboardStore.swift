import Foundation
import Observation

@Observable
final class ClipboardStore {
    var phoneClipboard: String = ""
    var clipboardHistory: [String] = []
    var isClipOperating = false
    var isRefreshing = false
    var clipSyncCount = 0
    var clipRetentionHours: Int = ClipConstants.defaultRetentionHours
    var clipRecords: [MacClipRecord] = []
    var clipRecordLookupByFeedID: [String: MacClipRecord] = [:]
    var clipFeedImages: [ClipFeedImage] = []
    var clipTextDates: [String: Date] = [:]
    var clipHistoryStamp = Date()
    @ObservationIgnored var clipDeltaInFlight = false
    @ObservationIgnored var clipImageFetchTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var clipThumbFetchTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var clipThumbFailedShas: Set<String> = []
    @ObservationIgnored var clipThumbPendingShas: [(sha: String, recordID: Int64?)] = []
    @ObservationIgnored var clipThumbNetworkInFlight = 0
    var phoneClipboardImageURL: URL?
    var lastSyncedImageSha256: String?
    var inFlightImageSha256: String?
    var linkPreviewEpoch = 0
    var heldPhoneClip: HeldPhoneClip?
    var lastNotifiedClip: String?
    @ObservationIgnored var inFlightImageTask: Task<Void, Never>?
}
