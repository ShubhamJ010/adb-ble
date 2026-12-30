import AppKit
import Foundation
import Observation

@Observable
final class ClipboardStore: SettingsAccessing {
    struct Dependencies {
        let settings: AppModelSettingsStore
        let ble: BleLink
        let link: LinkStore
        let device: DeviceStore
        let deviceSwitch: DeviceSwitchStore
        let macShare: MacShareStore
        let clipStore: MacClipStore
        let notifications: () -> NotificationStore?
        let markLocalPasteboardChange: () -> Void
        let log: (String) -> Void
        let prefetchLinkPreviewIfNeeded: (String) -> Void
        let notifyClipNotification: (String, String) -> Void
        let flushHeldAdbConnect: () -> Void
    }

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
    @ObservationIgnored var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var settings: AppModelSettingsStore { dependencies!.settings }
    var ble: BleLink { dependencies!.ble }
    var link: LinkStore { dependencies!.link }
    var device: DeviceStore { dependencies!.device }
    var deviceSwitch: DeviceSwitchStore { dependencies!.deviceSwitch }
    var macShare: MacShareStore { dependencies!.macShare }
    var clipStore: MacClipStore { dependencies!.clipStore }
    var defaults: UserDefaults { settings.defaults }
    var notifications: NotificationStore { dependencies!.notifications()! }

    func appendLog(_ text: String) {
        dependencies?.log(text)
    }

    func notifyClipNotification(_ text: String, source: String) {
        dependencies?.notifyClipNotification(text, source)
    }

    func requestImagePort() async -> (port: Int, psm: Int)? {
        await withCheckedContinuation { continuation in
            ble.requestImagePushPort { result in
                continuation.resume(returning: try? result.get())
            }
        }
    }

    func resolveClipText(_ displayText: String) -> String {
        clipRecordLookupByFeedID["text:\(displayText)"]?.textBody ?? displayText
    }

    /// One chronological feed derived from store-backed records + image cache.
    var clipFeed: [ClipFeedItem] {
        let visible = visibleClipRecords
        let imagesBySHA = Dictionary(
            clipFeedImages.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var items: [ClipFeedItem] = []
        items.reserveCapacity(visible.count)
        for record in visible {
            if record.isImage {
                guard let sha = record.sha256 ?? record.fileName, let image = imagesBySHA[sha] else { continue }
                items.append(.image(image))
            } else {
                let trimmed = record.trimmedText
                guard !trimmed.isEmpty else { continue }
                let display = record.isSensitive ? record.maskedText : trimmed
                items.append(.clip(display, date: record.date))
            }
        }
        items.sort { lhs, rhs in
            if lhs.date == rhs.date { return lhs.id < rhs.id }
            return lhs.date > rhs.date
        }
        return items
    }

    // MARK: - Pasteboard Helpers

    func copyHistoryItem(_ item: String) {
        let real = resolveClipText(item)
        copyToMacPasteboard(real)
        dependencies?.log("copied item to clipboard")
    }

    func copyToMacPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        dependencies?.markLocalPasteboardChange()
    }
}
