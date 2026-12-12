import AdbBleControl
import AppKit
import CoreBluetooth
import CryptoKit
import Foundation
import Observation

extension String {
    /// The URL when the whole string is a single-token `http(s)` link — the only
    /// shape the UI treats as a link (openable on the Mac, tappable on the Android).
    var singleLinkURL: URL? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(" "), !trimmed.contains("\n"),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }
}

/// Menu bar state and commands. All access happens on the main thread:
/// CoreBluetooth callbacks arrive on the main queue, and SwiftUI invokes
/// the views on it.
@Observable
final class AppModel {
    enum Keys {
        static let autoConnect = "autoConnect"
        static let autoUpdatePhoneApp = "autoUpdatePhoneApp"
        static let autoGattConnect = "autoGattConnect"
        static let timeout = "timeout"
        static let smartAutoSync = "smartAutoSync"
        /// Older builds stored the always-on toggle separately; kept for migration.
        static let legacySmartAlwaysOn = "smartAlwaysOn"
        static let clipboardNotify = "clipboardNotify"
        static let linkNotify = "linkNotify"
        static let linkPreviews = "linkPreviews"
        static let syncClipboardImages = "syncClipboardImages"
        static let clipScreenGate = "clipScreenGate"
        static let clipHistoryLimit = "clipHistoryLimit"
        static let autoSyncScreenshots = "autoSyncScreenshots"
        static let filterMacPushes = "filterMacPushes"
        static let pushedClips = "pushedClips"
        static let notifForwardEnabled = "notifForwardEnabled"
        static let screenGateEnabled = "screenGateEnabled"
        static let dndSyncEnabled = "dndSyncEnabled"
        static let quietHoursEnabled = "quietHoursEnabled"
        static let quietStartHour = "quietStartHour"
        static let quietEndHour = "quietEndHour"
        static let appSounds = "appSounds"
        static let notifHistory = "notifHistory"
        static let topAppLimit = "topAppLimit"
        static let hiddenTopApps = "hiddenTopApps"
        static let autoAcceptShares = "autoAcceptShares"
        static let autoMountStorage = "autoMountStorage"
        static let installSharedApks = "installSharedApks"
        static let copyReceivedImages = "copyReceivedImages"
        static let previewReceivedPDFs = "previewReceivedPDFs"
        static let aiAgentControlEnabled = "aiAgentControlEnabled"
        static let autoVideoHandover = "autoVideoHandover"
        static let macMediaMirror = "macMediaMirrorEnabled"
        static let macShareEnabled = "macShareEnabled"
        static let macShareReadOnly = "macShareReadOnly"
        static let macShareRequireUnlocked = "macShareRequireUnlocked"
        static let macShareScope = "macShareScope"
        static let macShareCustomPath = "macShareCustomPath"
        static let macShareToken = "macShareToken"
        static let macSharePort = "macSharePort"
    }

    // MARK: - Navigation

    var selectedTab: AppTab = .device {
        didSet {
            if selectedTab == .alerts {
                clearMenuBarAlerts()
            }
        }
    }

    // MARK: - Published state: ADB

    var isProbing = false
    var probeStarted: Date?
    var endpoint: Endpoint? {
        didSet {
            // Single cache point: every usable endpoint assignment persists
            // for next launch. Portless resets never overwrite the cache.
            if let endpoint, endpoint.isUsable, endpoint != oldValue {
                cachedAdbEndpoint = endpoint
                AdbEndpointCache.save(endpoint, to: adbEndpointCacheURL)
            }
        }
    }
    var deviceName: String?
    var adbState: AdbState = .unknown
    var isAdbConnected = false
    var isAdbConnecting = false
    /// True while the manual flow is only asking for the Android's IP and port.
    var isAdbFetching = false
    /// Ignore auto-connect until this time. A closing session still gets one
    /// in-flight CB04 snapshot that reports the port being shut down.
    var adbAutoConnectBlockedUntil: Date?
    var isAdbRefreshing = false
    var adbRefreshTimeoutWork: DispatchWorkItem?
    var rssi: Int?
    var lastSync: Date?
    var errorText: String?
    var bluetoothState: CBManagerState = .unknown
    var logs: [LogEntry] = []
    var launchAtLogin = LaunchAtLogin.isEnabled

    struct ErrorPresentation {
        let title: String
        let detail: String
    }

    var errorPresentation: ErrorPresentation? {
        guard let errorText, !errorText.isEmpty else { return nil }
        let lower = errorText.lowercased()

        if lower.contains("daemon not running")
            || lower.contains("failed to start daemon")
            || lower.contains("adb.501.log")
            || lower.contains("cannot connect to daemon") {
            return ErrorPresentation(
                title: "ADB server could not start",
                detail: "The Mac’s ADB service is unavailable. The app is reconnecting; quit and reopen AdbBle if the issue remains."
            )
        }
        if lower.contains("no route to host")
            || lower.contains("Android wi-fi ip missing")
            || lower.contains("Android & mac")
            || lower.contains("cannot reach") {
            return ErrorPresentation(
                title: "Android is not reachable",
                detail: "Make sure Android and Mac are on the same Wi-Fi. If the Android reconnected, ask it for its ADB port again."
            )
        }
        if lower.contains("connection refused") {
            return ErrorPresentation(
                title: "Wireless ADB refused connection",
                detail: "Check Wireless debugging on the Android and try connecting again."
            )
        }
        if lower.contains("timed out") || lower.contains("did not answer") {
            return ErrorPresentation(
                title: "The Android did not respond",
                detail: "Keep the Android nearby and unlocked, then retry."
            )
        }
        if lower.contains("bluetooth") {
            return ErrorPresentation(
                title: "Bluetooth is unavailable",
                detail: "Turn on Bluetooth in macOS System Settings, then try again."
            )
        }
        return ErrorPresentation(
            title: "Something went wrong",
            detail: errorText
        )
    }

    // MARK: - Published state: Android storage mount

    var isStorageMounted = false
    /// Loopback WebDAV server up without a Finder mount (rclone over HTTP).
    var isStorageHeadless = false
    /// Loopback WebDAV serving in either mode (Finder mount or headless).
    var isStorageServing: Bool { isStorageMounted || isStorageHeadless }
    var isStorageBusy = false
    var storageMountPath: String?
    var storageError: String?
    var storageInfo: PhoneFs.DeviceInfo?
    var storageRootItems: Int?
    var storageInfoAt: Date?
    /// Best WebDAV throughput seen on this link, bytes/s, in the direction the
    /// Android sees it. Nil until a transfer big enough to measure, then stable
    /// across refreshes. Cached per Wi-Fi + Android.
    var storagePeakDown: Double?
    var storagePeakUp: Double?
    var isStorageRefreshing = false
    /// Headless sync state for the storage card morph. Folder, direction, and
    /// bytes come from completed WebDAV transfers while headless.
    var storageSyncFolder: String?
    /// True once a session spans >1 folder/direction; label then shows first
    /// folder + "…" and completion notice stays direction-free.
    var storageSyncMulti = false
    var storageSyncDownload = false
    var storageSyncBytes: Int64 = 0
    var storageSyncRate: Double?
    var storageSyncActive = false
    var storageSyncDone = false
    // Mount plumbing: not UI state, so it stays out of observation.
    @ObservationIgnored var storageServer: WebDavServer?
    @ObservationIgnored var storageHostAlias: LocalBonjourHost?
    @ObservationIgnored var phoneFs: PhoneFs?
    @ObservationIgnored var storagePeakKey: String?
    @ObservationIgnored var storageIdleTimer: Timer?
    @ObservationIgnored var storageLastActivity = Date()
    @ObservationIgnored var storageSyncSettle: Task<Void, Never>?
    /// Bumped by every mount and unmount. An in-flight mount compares it after
    /// each suspension so a replaced attempt stops its listener instead of
    /// leaving a second mount pointing at an orphaned server.
    @ObservationIgnored var storageEpoch = 0

    // MARK: - Published state: Mac -> Android video stream

    /// File name currently offered/as streaming to the phone; nil = idle.
    var activeStreamName: String?
    var isAutoVideoHandoverEnabled: Bool {
        didSet {
            defaults.set(isAutoVideoHandoverEnabled, forKey: Keys.autoVideoHandover)
            applyMediaWatcherState()
            appendLog("auto video handover \(isAutoVideoHandoverEnabled ? "on" : "off")")
        }
    }
    @ObservationIgnored var streamServer: MacStreamServer?
    /// True while the active offer is a local-file LAN server stream
    /// (vs a web-link offer). Observed: Device tab button toggles stop
    /// only for local streams.
    var activeStreamIsLocal = false
    @ObservationIgnored var mediaWatcher = LocalMediaWatcher()
    @ObservationIgnored var streamAuto = false
    @ObservationIgnored var streamOpened = false
    /// Last auto web-link offer (URL sans ?t=) for the 15s pause/resume cooldown.
    @ObservationIgnored var lastWebOfferURL: String?
    @ObservationIgnored var lastWebOfferAt = Date.distantPast
    @ObservationIgnored var streamIdleWork: DispatchWorkItem?
    /// A file/tab scan is running for an offer; blocks re-entrant offers.
    @ObservationIgnored var offerInFlight = false
    /// Set when auto is turned on (or restored at launch): offer once on the
    /// first paused emit instead of waiting for a play->pause edge.
    @ObservationIgnored var pendingAutoOfferCheck = false
    /// Last non-nil playing value. Survives nil emits (helper death) so a
    /// respawned helper's first paused emit still counts as an edge.
    @ObservationIgnored var lastMediaWasPlaying = false

    /// Mac Now Playing mirrored to the phone; nil = nothing to mirror.
    var macMediaState: PhoneMediaState?
    var isMacMediaMirrorEnabled: Bool {
        didSet {
            defaults.set(isMacMediaMirrorEnabled, forKey: Keys.macMediaMirror)
            applyMacMediaMirrorState()
            appendLog("mac media mirror \(isMacMediaMirrorEnabled ? "on" : "off")")
        }
    }
    @ObservationIgnored var mediaRemoteSource = MediaRemoteSource()
    @ObservationIgnored var macMediaKey: String?
    /// Observed: Device tab media subtitles read current Mac playback here.
    var lastMediaInfo: MediaRemoteSource.Info?

    // MARK: - Published state: Share (ADR-008)

    /// Files the Android is holding for this Mac; empty when nothing waits.
    var phoneShares: [PhoneShare] = []
    /// Android's own count, so the transfer can start before the manifest lands.
    var phoneShareCount = 0
    var isShareRefreshing = false
    /// The floating pill's state. Nil hides it.
    var transfer: TransferState?
    // Transfer plumbing: work items and retry sources, not UI state.
    @ObservationIgnored var shareFs: PhoneFs?
    @ObservationIgnored var shareTask: Task<Void, Never>?
    /// Identity of the run that owns the task. A cancelled run keeps unwinding
    /// after a new one starts, so every mutation is gated on this token.
    @ObservationIgnored var shareRun: UUID?
    /// Remote batch folder for an outgoing send, so a cancel can delete it.
    @ObservationIgnored var pendingSendRoot: String?
    /// Batch folder name kept stable across Retry, so one send never makes two.
    @ObservationIgnored var pendingSendBatch: String?
    /// Phone dest folder for an outgoing send, kept stable across Retry.
    @ObservationIgnored var pendingSendDest: String?
    @ObservationIgnored var pendingReceive: [PhoneShare] = []
    @ObservationIgnored var pendingReceiveBatch: String?
    @ObservationIgnored var pendingReceiveFolder: URL?
    @ObservationIgnored var pendingReceiveURLs: [URL] = []
    @ObservationIgnored var pendingSendURLs: [URL] = []
    /// Last finished transfer, so the pill's Finder button still resolves after
    /// the capsule has been dismissed.
    @ObservationIgnored var lastRevealURL: URL?
    @ObservationIgnored var shareStartedAt = Date()
    /// Set when the phone's slot empties mid-pull, so a socket error is a cancel.
    @ObservationIgnored var shareSlotEmptied = false
    @ObservationIgnored let transferProgressGate = TransferProgressGate()
    @ObservationIgnored var controlServer: ControlServer?
    /// Pending periodic `control.sock` health check while agent control is on.
    @ObservationIgnored var controlEnsureTimerWork: DispatchWorkItem?
    /// Idempotency replay store: `method␟key` -> last terminal response,
    /// bound to a hash of its params (same key + diff params = conflict).
    @ObservationIgnored var controlIdempotencyCache: [String: ControlIdempotencyEntry] = [:]
    @ObservationIgnored var caffeinateAssertionID: UInt32 = 0
    @ObservationIgnored var caffeinateTimerWork: DispatchWorkItem?
    @ObservationIgnored var screenLockedProvider: () -> Bool = AppModel.defaultScreenLockedCheck
    /// Assertion factory, injectable so tests never depend on a real
    /// IOPM assertion succeeding on the host (CI runners can refuse it).
    @ObservationIgnored var caffeinateAssertionProvider: () -> UInt32? = AppModel.defaultCaffeinateAssertion
    var caffeinateExpiresAt: Date?

    /// Automatically download files shared while the phone link is up, instead
    /// of asking Accept/Reject in the pill first.
    var isAutoAcceptSharesEnabled: Bool {
        didSet { defaults.set(isAutoAcceptSharesEnabled, forKey: Keys.autoAcceptShares) }
    }

    /// Mount the phone's `/sdcard` in Finder automatically when BLE connects.
    var isAutoMountStorageEnabled: Bool {
        didSet { defaults.set(isAutoMountStorageEnabled, forKey: Keys.autoMountStorage) }
    }

    /// Offer a one-tap install after sending an `.apk` to the phone.
    var isInstallSharedApksEnabled: Bool {
        didSet { defaults.set(isInstallSharedApksEnabled, forKey: Keys.installSharedApks) }
    }

    /// Put a shared image on this Mac's clipboard when it lands.
    var isCopyReceivedImagesEnabled: Bool {
        didSet { defaults.set(isCopyReceivedImagesEnabled, forKey: Keys.copyReceivedImages) }
    }

    /// Open a shared PDF in Quick Look when it lands.
    var isPreviewReceivedPDFsEnabled: Bool {
        didSet { defaults.set(isPreviewReceivedPDFsEnabled, forKey: Keys.previewReceivedPDFs) }
    }

    // MARK: - Published state: Clipboard

    var phoneClipboard: String = ""
    var clipboardHistory: [String] = []
    var isClipOperating = false
    var isRefreshing = false
    var clipSyncCount = 0
    var isGattConnected = false

    /// How many cards the feed keeps. Mirrors the Android's clipboard ring size,
    /// which the Android maintains even while the Mac is disconnected.
    var clipHistoryLimit = 10

    /// Images received from the Android, newest first. Text and links come from
    /// `clipboardEntries`; `clipFeed` merges both into one ordered list.
    var clipFeedImages: [ClipFeedImage] = []

    /// When each text clip entered the feed, so text and images merge in order.
    var clipTextDates: [String: Date] = [:]

    /// Anchor for history entries the Mac has not seen arrive live.
    var clipHistoryStamp = Date()

    // MARK: - Published state: Image Clipboard

    var phoneClipboardImageURL: URL?
    var phoneClipboardImageThumbnail: NSImage?
    var phoneClipboardImageDimensions: CGSize?
    var phoneClipboardImageSize: Int?
    var phoneClipboardImageDate: Date?
    var lastSyncedImageSha256: String?
    /// Latest phone-image download in flight; a newer sha cancels + supersedes it
    /// so an out-of-order finish can't overwrite the clipboard with a stale image.
    var inFlightImageDownload: (sha256: String, httpTask: URLSessionDownloadTask?, l2capTask: Task<Void, Never>?)?
    static let maxImageBytes = 12 * 1024 * 1024

    /// Smart Auto Sync — seamless two-way clipboard mirroring between Mac and Android
    /// with intelligent standby and automatic handover on sleep and wake.
    /// Off by default: Pull / Push stay manual.
    var isSmartAutoSync: Bool {
        didSet {
            defaults.set(isSmartAutoSync, forKey: Keys.smartAutoSync)
            applySmartSyncState()
        }
    }

    /// “Notify Clipboard Changes” — a Mac notification every time the clipboard
    /// changes on either side.
    var isClipboardNotifyEnabled: Bool {
        didSet {
            defaults.set(isClipboardNotifyEnabled, forKey: Keys.clipboardNotify)
            ble.setPasteboardAlertEnabled(isClipboardNotifyEnabled)
        }
    }

    /// “Notify Shared Links” — a rich Mac notification with domain and Open Link action
    /// whenever a link is shared. Defaults to ON.
    var isLinkNotifyEnabled: Bool {
        didSet {
            defaults.set(isLinkNotifyEnabled, forKey: Keys.linkNotify)
            applySmartSyncState()
        }
    }

    /// “Rich Link Previews” — fetches Open Graph title, description, favicon, and
    /// preview image on the Mac for copied links. Defaults to ON.
    var isLinkPreviewsEnabled: Bool {
        didSet {
            defaults.set(isLinkPreviewsEnabled, forKey: Keys.linkPreviews)
            linkPreviewEpoch &+= 1
        }
    }

    /// Bumped on main thread whenever `LinkPreviewCache` finishes caching a URL.
    var linkPreviewEpoch = 0

    func linkPreview(for url: URL) -> LinkPreview? {
        _ = linkPreviewEpoch
        guard isLinkPreviewsEnabled else { return nil }
        return LinkPreviewCache.shared.memoryCachedPreview(for: url)
    }

    func ensureLinkPreview(for url: URL, onUpdate: (() -> Void)? = nil) {
        guard isLinkPreviewsEnabled else { return }
        LinkPreviewCache.shared.ensurePreview(for: url) { [weak self] in
            guard let self, self.isLinkPreviewsEnabled else { return }
            self.linkPreviewEpoch &+= 1
            onUpdate?()
        }
    }

    func prefetchLinkPreviewIfNeeded(for text: String) {
        guard isLinkPreviewsEnabled, let url = text.singleLinkURL else { return }
        ensureLinkPreview(for: url)
    }

    /// “Sync Clipboard Images” — automatically syncs images copied to clipboard between
    /// Mac and Android. Defaults to ON.
    var isSyncClipboardImagesEnabled: Bool {
        didSet {
            defaults.set(isSyncClipboardImagesEnabled, forKey: Keys.syncClipboardImages)
            ble.syncClipboardImagesEnabled = isSyncClipboardImagesEnabled
            ble.writeClipboardImageSyncEnabled(isSyncClipboardImagesEnabled)
            if !isSyncClipboardImagesEnabled && isAutoSyncScreenshotsEnabled {
                isAutoSyncScreenshotsEnabled = false
            }
        }
    }

    /// “Copy Only When Screen On” — clips from this Mac are written to the Android
    /// clipboard only while its screen is on. Off by default, so a normal sync
    /// never holds a clip back.
    var isClipScreenGateEnabled: Bool {
        didSet {
            defaults.set(isClipScreenGateEnabled, forKey: Keys.clipScreenGate)
            syncPhoneNotifSettings()
        }
    }

    /// One clip held back while the Android screen is off: text or image bytes.
    enum HeldPhoneClip {
        case text(String)
        case image(Data, mimeType: String)
    }

    /// Newest Mac clip waiting for the Android screen to wake. One slot only.
    var heldPhoneClip: HeldPhoneClip?
    /// An ADB request waiting for the Android screen to wake.
    var isAdbHeldForScreenOn = false
    /// The held request was the fetch step, not a connect. Resumes the same step.
    var isAdbHeldFetchOnly = false

    /// True while Mac→Android clipboard must stay local (gate on, screen off).
    var isPhoneClipHeldNow: Bool {
        isClipScreenGateEnabled && !isPhoneScreenOn
    }

    /// “Auto-Sync Screenshots” — watches Android OEM screenshot folders via MediaStore
    /// and syncs newly captured screenshots without tapping Copy. Off by default.
    var isAutoSyncScreenshotsEnabled: Bool {
        didSet {
            let enabled = isSyncClipboardImagesEnabled && isAutoSyncScreenshotsEnabled
            defaults.set(enabled, forKey: Keys.autoSyncScreenshots)
            if isAutoSyncScreenshotsEnabled != enabled {
                isAutoSyncScreenshotsEnabled = enabled
            } else {
                ble.writeScreenshotSyncEnabled(enabled)
            }
        }
    }

    /// The link policy is needed by two-way sync, clip notifications, notif forwarding, and auto GATT connect.
    var wantsLiveLink: Bool {
        isSmartAutoSync || isClipboardNotifyEnabled || isLinkNotifyEnabled || isNotifForwardEnabled || autoGattConnect
    }

    // MARK: - Published state: Android Notification Forwarding (CB06)

    var isNotifForwardEnabled: Bool {
        didSet {
            defaults.set(isNotifForwardEnabled, forKey: Keys.notifForwardEnabled)
            applySmartSyncState()
        }
    }

    var isScreenGateEnabled: Bool {
        didSet {
            defaults.set(isScreenGateEnabled, forKey: Keys.screenGateEnabled)
            syncPhoneNotifSettings()
        }
    }

    var isDndSyncEnabled: Bool {
        didSet {
            defaults.set(isDndSyncEnabled, forKey: Keys.dndSyncEnabled)
            syncPhoneNotifSettings()
        }
    }

    var isQuietHoursEnabled: Bool {
        didSet {
            defaults.set(isQuietHoursEnabled, forKey: Keys.quietHoursEnabled)
            if !isInQuietHours {
                NotificationForwarder.shared.flushQuietQueueIfNeeded(inQuietHours: false)
            }
        }
    }

    var quietStartHour: Int {
        didSet { defaults.set(quietStartHour, forKey: Keys.quietStartHour) }
    }

    var quietEndHour: Int {
        didSet { defaults.set(quietEndHour, forKey: Keys.quietEndHour) }
    }

    var topAppLimit: Int = 5
    var topApps: [TopAppInfo] = []
    /// Apps switched off for forwarding. Kept locally because the Android's
    /// config drops disabled packages, which would otherwise lose the entry.
    var hiddenTopApps: [TopAppInfo] = []
    var notifHistory: [NotifEntry] = []
    var persistNotifWork: DispatchWorkItem?
    var notifFilterAppHash: UInt16? = nil
    var isPhoneScreenOn = false
    /// True once a screen state arrived this link; `isPhoneScreenOn` alone
    /// can't distinguish "off" from "not yet known" (CLI `status.screenOn`).
    var phoneScreenStateKnown = false
    /// Frontmost / previous distinct package from CB07 telemetry (nil
    /// without phone Usage Access). Exposed via CLI `status`.
    var phoneForegroundApp: String?
    var phonePreviousApp: String?
    var phoneNotifPermGranted = true
    var phoneUsagePermGranted = true
    var phoneHttpPort = 0
    var phoneL2capPsm = 0
    var phoneDndFilter = 1
    var activeCall: PhoneCallState?
    var mediaState: PhoneMediaState?
    /// Incremented when cached app icons finish downloading so SwiftUI re-reads IconCache.
    var iconCacheEpoch = 0
    /// Temporary menubar badge count; auto-clears after 20s or when opening Alerts tab.
    var menuBarAlertCount = 0
    var menuBarAlertTask: Task<Void, Never>?
    var appSounds: [String: String] = [:]

    // MARK: - Published state: Device telemetry

    /// Battery percentage last read from the Android, `nil` before the first read.
    var batteryPct: Int?
    /// Whether the Android is charging / plugged in.
    var isCharging = false
    /// Current sound profile of the Android.
    var ringerMode: RingerMode?
    /// Number of active notifications on the Android.
    var notificationCount = 0
    /// Android app version reported over CB07 telemetry.
    var phoneAppVersionCode: Int?
    var phoneAppVersionName: String?
    var phoneAppBuild: String?
    /// Which optional access the Android app holds, keyed like `bt`, `notif`.
    var phonePermissions: [String: Bool] = [:]
    /// State of the on-demand ADB update, shown on the Device tab.
    var phoneUpdateState: PhoneUpdateState = .idle
    /// True while an on-demand ADB session is open for any task.
    var isOnDemandAdbBusy = false
    /// Version+build key already auto-updated this launch, so telemetry ticks
    /// cannot start a second install.
    var pendingUpdateKey: String?
    /// The clear-notifications call is in flight.
    var isClearingNotifications = false
    /// Long-lived `adb track-devices` monitor task.
    var adbTrackTask: Task<Void, Never>?
    /// True once this app spawned an `adb` command, so quit cleans up the daemon
    /// even if `track-devices` never started (e.g. setup scan only).
    var hasStartedAdb = false
    /// Last clip announced (either side), so a Android copy isn't echoed as a Mac one.
    var lastNotifiedClip: String?

    // MARK: - Smart link state

    var smartLinkPhase: SmartLinkPhase = .off
    var nextReconnectAt: Date?

    var backoffStep = 0
    let backoffDelays: [TimeInterval] = [1, 2, 5, 10, 30, 60]
    /// Slow probe cadence once the back-off chain is exhausted (standby).
    static let sleepProbeInterval: TimeInterval = 60
    var reconnectWork: DispatchWorkItem?
    var linkGeneration = 0

    /// One operation replayed after the link comes back, so a timeout does not
    /// force the user to press the button again. Budget resets on each drop.
    var pendingReconnectRetry: (() -> Void)?
    var reconnectRetryBudget = 0
    /// Keeps App Nap from throttling the reconnect timers while a live link is wanted.
    var activityToken: NSObjectProtocol?

    /// Run `adb connect` automatically when the Android replies.
    var autoConnect: Bool {
        didSet { defaults.set(autoConnect, forKey: Keys.autoConnect) }
    }

    /// Opt-in local Unix socket (`control.sock`, mode 0600) for AI agents & CLI.
    var aiAgentControlEnabled: Bool {
        didSet {
            defaults.set(aiAgentControlEnabled, forKey: Keys.aiAgentControlEnabled)
            applyControlServerState()
        }
    }

    // MARK: - Mac share (phone→Mac WebDAV, AppModel+MacShare.swift)

    var macShareEnabled: Bool {
        didSet {
            defaults.set(macShareEnabled, forKey: Keys.macShareEnabled)
            syncMacShare()
        }
    }
    var macShareReadOnly: Bool {
        didSet {
            defaults.set(macShareReadOnly, forKey: Keys.macShareReadOnly)
            macShareServer?.isReadOnly = macShareReadOnly
        }
    }
    var macShareRequireUnlocked: Bool {
        didSet {
            defaults.set(macShareRequireUnlocked, forKey: Keys.macShareRequireUnlocked)
            refreshMacShareGate()
        }
    }
    var macShareScopeRaw: String {
        didSet {
            defaults.set(macShareScopeRaw, forKey: Keys.macShareScope)
            restartMacShareIfServing()
        }
    }
    var macShareCustomPath: String? {
        didSet {
            defaults.set(macShareCustomPath, forKey: Keys.macShareCustomPath)
            restartMacShareIfServing()
        }
    }
    /// Stable per-install Basic Auth password. Random hex, never the Mac
    /// login password, regenerated only if storage is wiped.
    let macShareToken: String
    let macSharePort: Int
    /// Live share state for Settings. Nil URL = not serving.
    var macSharePublicURL: String?
    /// Last start failure, shown in the endpoint row until a start succeeds.
    var macShareLastError: String?
    @ObservationIgnored var macShareServer: WebDavServer?
    @ObservationIgnored var macShareStarting = false
    @ObservationIgnored var macShareBindIP: String?
    @ObservationIgnored var macShareEpoch = 0
    /// Lock-screen gate read on the WebDAV queue; lock-protected because
    /// AppModel state itself is main-thread only.
    @ObservationIgnored let macShareGate = MacShareGate()

    /// Update the Android app when telemetry shows a newer version ships
    /// in this Mac build. The install runs over a short, temporary ADB session.
    var autoUpdatePhoneApp: Bool {
        didSet {
            defaults.set(autoUpdatePhoneApp, forKey: Keys.autoUpdatePhoneApp)
            appendLog("automatic Android app updates \(autoUpdatePhoneApp ? "on" : "off")")
            if autoUpdatePhoneApp {
                maybeAutoUpdatePhoneApp()
            }
        }
    }

    /// Automatically connect to Android GATT server (CB00) when discovered.
    var autoGattConnect: Bool {
        didSet {
            defaults.set(autoGattConnect, forKey: Keys.autoGattConnect)
            ble.autoGattConnect = autoGattConnect
            applySmartSyncState()
            if autoGattConnect && !isGattConnected {
                connectGatt()
            } else if !wantsLiveLink && isGattConnected {
                ble.disconnectGatt()
            }
            appendLog("auto gatt connect \(autoGattConnect ? "on" : "off")")
        }
    }

    /// Seconds to wait for the Android's beacon.
    var timeout: Double {
        didSet { defaults.set(timeout, forKey: Keys.timeout) }
    }

    /// Exclude clips pushed from Mac from appearing in Android clipboard history and pull.
    /// Defaults to true (defaults-on). Can be changed in Settings or via CLI:
    /// `defaults write in.sj010.adbble.mac filterMacPushes -bool false`
    var filterMacPushes: Bool {
        didSet {
            defaults.set(filterMacPushes, forKey: Keys.filterMacPushes)
            appendLog("filter mac pushes \(filterMacPushes ? "on" : "off")")
        }
    }

    var pushedClipsList: [String] = []
    var pushedClips: Set<String> = []

    func recordPushedClip(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pushedClips.insert(trimmed)
        if pushedClipsList.contains(trimmed) {
            pushedClipsList.removeAll { $0 == trimmed }
        }
        pushedClipsList.insert(trimmed, at: 0)
        if pushedClipsList.count > 50 {
            let removed = pushedClipsList.removeLast()
            pushedClips.remove(removed)
        }
        defaults.set(pushedClipsList, forKey: Keys.pushedClips)
    }

    func isMacPushed(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if pushedClips.contains(trimmed) { return true }

        // A push can come back clamped by the Android's byte cap. Only then is a
        // prefix/contains match meaningful, and only for long enough text.
        guard trimmed.hasSuffix("…") || trimmed.hasSuffix("...") else { return false }
        // Strip only the trailing ellipsis, so ellipses inside the clip survive.
        let unclipped = trimmed.hasSuffix("…") ? String(trimmed.dropLast()) : String(trimmed.dropLast(3))
        let clean = unclipped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count >= 20 else { return false }
        return pushedClips.contains { $0.hasPrefix(clean) || $0.contains(clean) }
    }

    // MARK: - Dependencies

    let ble = BleHandshake()
    let adb: AdbRunning
    let setup: SetupCoordinator
    let defaults: UserDefaults
    let adbEndpointCacheURL: URL
    /// Last phone-reported ADB endpoint, loaded from `adbEndpointCacheURL` at
    /// launch so Connect/Auto ADB can try it before asking the phone again.
    @ObservationIgnored var cachedAdbEndpoint: Endpoint?
    static let maxLogLines = 25

    init(
        adb: AdbRunning = AdbRunner(),
        defaults: UserDefaults = .standard,
        startsControlServer: Bool = true,
        adbEndpointCacheURL: URL = AdbEndpointCache.defaultURL
    ) {
        self.adb = adb
        self.defaults = defaults
        self.adbEndpointCacheURL = adbEndpointCacheURL
        cachedAdbEndpoint = AdbEndpointCache.load(from: adbEndpointCacheURL)
        self.setup = SetupCoordinator(adb: adb, defaults: defaults)
        defaults.register(defaults: [
            Keys.filterMacPushes: true,
            Keys.linkNotify: true,
            Keys.linkPreviews: true,
            Keys.syncClipboardImages: true,
            Keys.autoGattConnect: true,
            Keys.autoConnect: false,
            Keys.autoUpdatePhoneApp: true,
            Keys.autoAcceptShares: true,
            Keys.autoMountStorage: false,
            Keys.installSharedApks: true,
            Keys.copyReceivedImages: true,
            Keys.previewReceivedPDFs: true,
            Keys.aiAgentControlEnabled: false,
            Keys.autoVideoHandover: false,
            Keys.macMediaMirror: false,
            Keys.macShareEnabled: false,
            Keys.macShareReadOnly: true,
            Keys.macShareRequireUnlocked: true,
            Keys.macSharePort: 52811
        ])
        autoConnect = defaults.bool(forKey: Keys.autoConnect)
        aiAgentControlEnabled = defaults.bool(forKey: Keys.aiAgentControlEnabled)
        isAutoVideoHandoverEnabled = defaults.bool(forKey: Keys.autoVideoHandover)
        isMacMediaMirrorEnabled = defaults.bool(forKey: Keys.macMediaMirror)
        macShareEnabled = defaults.bool(forKey: Keys.macShareEnabled)
        macShareReadOnly = defaults.bool(forKey: Keys.macShareReadOnly)
        macShareRequireUnlocked = defaults.bool(forKey: Keys.macShareRequireUnlocked)
        macShareScopeRaw = defaults.string(forKey: Keys.macShareScope) ?? LocalMacFs.Scope.curated.rawValue
        macShareCustomPath = defaults.string(forKey: Keys.macShareCustomPath)
        if let storedToken = defaults.string(forKey: Keys.macShareToken), storedToken.count >= 16 {
            macShareToken = storedToken
        } else {
            let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            defaults.set(token, forKey: Keys.macShareToken)
            macShareToken = token
        }
        let storedPort = defaults.integer(forKey: Keys.macSharePort)
        macSharePort = storedPort > 0 ? storedPort : 52811
        autoUpdatePhoneApp = defaults.bool(forKey: Keys.autoUpdatePhoneApp)
        let storedAutoGatt = defaults.object(forKey: Keys.autoGattConnect) as? Bool ?? true
        autoGattConnect = storedAutoGatt
        let storedTimeout = defaults.double(forKey: Keys.timeout)
        timeout = storedTimeout > 0 ? storedTimeout : BleProtocol.defaultTimeout
        // The old standalone always-on toggle is folded into Smart Auto Sync.
        isSmartAutoSync = defaults.bool(forKey: Keys.smartAutoSync)
            || defaults.bool(forKey: Keys.legacySmartAlwaysOn)
        isClipboardNotifyEnabled = defaults.bool(forKey: Keys.clipboardNotify)
        isLinkNotifyEnabled = defaults.object(forKey: Keys.linkNotify) as? Bool ?? true
        isLinkPreviewsEnabled = defaults.object(forKey: Keys.linkPreviews) as? Bool ?? true
        let syncImagesEnabled = defaults.object(forKey: Keys.syncClipboardImages) as? Bool ?? true
        isSyncClipboardImagesEnabled = syncImagesEnabled
        isAutoSyncScreenshotsEnabled = syncImagesEnabled
            && defaults.bool(forKey: Keys.autoSyncScreenshots)
        isClipScreenGateEnabled = defaults.bool(forKey: Keys.clipScreenGate)
        filterMacPushes = defaults.object(forKey: Keys.filterMacPushes) as? Bool ?? true
        isAutoAcceptSharesEnabled = defaults.object(forKey: Keys.autoAcceptShares) as? Bool ?? true
        isAutoMountStorageEnabled = defaults.bool(forKey: Keys.autoMountStorage)
        isInstallSharedApksEnabled = defaults.object(forKey: Keys.installSharedApks) as? Bool ?? true
        isCopyReceivedImagesEnabled = defaults.object(forKey: Keys.copyReceivedImages) as? Bool ?? true
        isPreviewReceivedPDFsEnabled = defaults.object(forKey: Keys.previewReceivedPDFs) as? Bool ?? true
        isNotifForwardEnabled = defaults.bool(forKey: Keys.notifForwardEnabled)
        isScreenGateEnabled = defaults.object(forKey: Keys.screenGateEnabled) as? Bool ?? true
        isDndSyncEnabled = defaults.object(forKey: Keys.dndSyncEnabled) as? Bool ?? true
        isQuietHoursEnabled = defaults.bool(forKey: Keys.quietHoursEnabled)
        let qs = defaults.object(forKey: Keys.quietStartHour) as? Int
        let qe = defaults.object(forKey: Keys.quietEndHour) as? Int
        quietStartHour = qs ?? 22
        quietEndHour = qe ?? 7
        let storedLimit = defaults.object(forKey: Keys.topAppLimit) as? Int
        topAppLimit = min(12, max(1, storedLimit ?? 5))
        let storedClipLimit = defaults.object(forKey: Keys.clipHistoryLimit) as? Int
        clipHistoryLimit = min(50, max(5, storedClipLimit ?? 10))
        appSounds = (defaults.dictionary(forKey: Keys.appSounds) as? [String: String]) ?? [:]
        if let histData = defaults.data(forKey: Keys.notifHistory),
           let decoded = try? JSONDecoder().decode([NotifEntry].self, from: histData) {
            notifHistory = decoded
        }
        if let hiddenData = defaults.data(forKey: Keys.hiddenTopApps),
           let decoded = try? JSONDecoder().decode([TopAppInfo].self, from: hiddenData) {
            hiddenTopApps = decoded.map { app in
                var copy = app
                copy.enabled = false
                return copy
            }
        }

        pushedClipsList = defaults.stringArray(forKey: Keys.pushedClips) ?? []
        pushedClips = Set(pushedClipsList)

        ble.autoGattConnect = storedAutoGatt
        ble.syncClipboardImagesEnabled = isSyncClipboardImagesEnabled
        ble.setNotifForwarding(isNotifForwardEnabled)

        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let val = self.defaults.object(forKey: Keys.filterMacPushes) as? Bool ?? true
            if val != self.filterMacPushes {
                self.filterMacPushes = val
            }
        }

        ble.onEndpoint = { [weak self] endpoint, rssi, name in
            self?.handleReply(endpoint, rssi: rssi, name: name)
        }
        ble.onTimeout = { [weak self] in
            self?.handleTimeout()
        }
        ble.onStateChange = { [weak self] state in
            self?.handleBluetoothStateChange(state)
        }
        ble.onPhoneClipReceived = { [weak self] text in
            self?.handlePhoneClipNotify(text)
        }
        ble.onPhoneImageAvailable = { [weak self] port, size, sha256, psm in
            self?.handlePhoneImageAvailable(port: port, size: size, sha256: sha256, psm: psm)
        }
        ble.onShareManifest = { [weak self] count in
            self?.handleShareManifest(count)
        }
        ble.onImagePushPortReady = { [weak self] port, psm in
            guard let self else { return }
            if port > 0 { self.phoneHttpPort = port }
            self.phoneL2capPsm = psm
        }
        ble.onMacImageDetected = { [weak self] rawData, mimeType in
            self?.handleMacImageDetected(rawData, mimeType: mimeType)
        }
        ble.shouldHoldClipForPhone = { [weak self] in
            self?.isPhoneClipHeldNow ?? false
        }
        ble.onClipHeld = { [weak self] text in
            self?.holdPhoneClip(text)
        }
        ble.onMacClipCopied = { [weak self] text in
            guard let self, text != self.lastNotifiedClip else { return }
            self.lastNotifiedClip = text
            self.notifyClipAlert(text, source: "Mac")
        }
        ble.onClipPushed = { [weak self] text in
            self?.recordPushedClip(text)
        }
        ble.onAutoWriteFailed = { [weak self] text, err in
            self?.handleAutoWriteFailed(text: text, error: err)
        }
        ble.onGattStatusChange = { [weak self] connected in
            self?.handleGattStatus(connected)
        }
        ble.onLinkLost = { [weak self] in
            self?.handleLinkLost()
        }
        ble.onNotifConfigReceived = { [weak self] dict in
            self?.handleNotifConfig(dict)
        }
        ble.onPhoneNotifReceived = { [weak self] dict in
            self?.handlePhoneNotif(dict)
        }
        ble.onPhoneNotifBatchReceived = { [weak self] arr in
            for item in arr { self?.handlePhoneNotif(item) }
        }
        ble.onPhoneNotifDelta = { [weak self] dict in
            self?.handlePhoneNotifDelta(dict)
        }
        ble.onPhoneNotifRemoved = { [weak self] nk in
            self?.handlePhoneNotifRemoved(nk)
        }
        ble.onPhoneCallState = { [weak self] dict in
            self?.handlePhoneCallState(dict)
        }
        ble.onPhoneMediaState = { [weak self] dict in
            self?.handlePhoneMediaState(dict)
        }
        ble.onMacMediaCommand = { [weak self] cmd in
            self?.macMediaCommand(cmd)
        }
        ble.onStreamOpened = { [weak self] dismissed in
            guard let self else { return }
            if dismissed {
                self.stopStream(sendCancel: false)
            } else {
                self.markStreamOpened()
            }
        }
        ble.onPhoneScreenState = { [weak self] on in
            self?.updatePhoneScreenState(on)
        }
        ble.onPhoneBatteryAlert = { [weak self] pct, charging in
            guard let self, self.isNotifForwardEnabled, !charging else { return }
            NotificationForwarder.shared.showLowBatteryAlert(pct: pct)
            self.appendLog("Android battery low: \(pct)%")
        }
        ble.onTelemetryReceived = { [weak self] telemetry in
            self?.applyTelemetry(telemetry)
        }
        ble.onAdbState = { [weak self] state, wifiIp in
            self?.handleAdbState(state, wifiIp: wifiIp)
        }

        NotificationForwarder.shared.onReplyAction = { [weak self] nk, text in
            self?.replyToNotif(notifKey: nk, text: text)
        }
        NotificationForwarder.shared.onMarkReadAction = { [weak self] nk in
            self?.markNotifRead(notifKey: nk)
        }
        NotificationForwarder.shared.onDismissAction = { [weak self] nk in
            self?.dismissNotif(notifKey: nk)
        }
        MacNowPlayingBridge.shared.configure { [weak self] cmd in
            self?.sendMediaCommand(cmd)
        }

        mediaWatcher.onPause = { [weak self] in self?.offerPausedMedia() }
        mediaWatcher.onResume = { [weak self] in
            guard let self else { return }
            self.cancelAutoStreamOffer(matching: self.lastMediaInfo)
        }
        if isAutoVideoHandoverEnabled {
            mediaWatcher.start()
            pendingAutoOfferCheck = true
        }
        mediaRemoteSource.onInfo = { [weak self] info in self?.handleMediaRemoteInfo(info) }
        if isMacMediaMirrorEnabled || isAutoVideoHandoverEnabled { mediaRemoteSource.start() }

        ble.pairToken = PairToken.bytes
        setup.onAdbUsed = { [weak self] in
            self?.hasStartedAdb = true
        }
        setup.onPairTokenWritten = { [weak self] in
            guard let self else { return }
            self.ble.writePairToken()
            if !self.isGattConnected && self.wantsLiveLink {
                self.forceReconnectSmartLink()
            }
        }
        ble.prepare()

        // Restore persistent log history from ~/Library/Logs/AdbBle/app.log
        let historicalLogs = PersistentLogStore.shared.loadRecentEntries(limit: Self.maxLogLines)
        if !historicalLogs.isEmpty {
            self.logs = historicalLogs
        }

        refreshMacShareGate()
        appendLog("ready")

        // A hard kill skips the unmount, and the orphaned NetFS mount freezes
        // every app that stats /Volumes until it is detached. One shot, off main.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = StorageMountDoctor.sweepStaleLoopbackMounts()
            guard !outcome.cleared.isEmpty || !outcome.stuck.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                for path in outcome.cleared {
                    self.appendLog("storage: dropped dead mount \(path)")
                }
                for path in outcome.stuck {
                    self.appendLog("storage: dead mount stuck \(path) · reboot clears it")
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Drop the mount while the GATT link can still tell the Android to stop.
            self?.stopCaffeinate(reason: "app quit")
            self?.cancelControlEnsureTimer()
            self?.controlServer?.stop()
            self?.mediaRemoteSource.stop()
            self?.stopStream(sendCancel: false)
            self?.stopMacShare()
            self?.unmountStorage()
            self?.shutdownAdbForQuit()
        }

        observeSystemWake()
        ble.setPasteboardAlertEnabled(isClipboardNotifyEnabled)
        applySmartSyncState()
        // Throwaway snapshot models must not steal the live app's socket.
        if startsControlServer {
            applyControlServerState()
        }

    }

    // MARK: - Derived UI state

    var menuIcon: String {
        if !bluetoothOK {
            return "bluetooth.slash"
        }
        if isSmartAutoSync {
            switch smartLinkPhase {
            case .connected:
                return "arrow.triangle.2.circlepath.circle.fill"
            case .reconnecting:
                return "arrow.triangle.2.circlepath"
            case .sleeping, .off:
                return isGattConnected ? "arrow.triangle.2.circlepath.circle.fill" : "antenna.radiowaves.left.and.right.slash"
            }
        }
        return endpoint == nil ? "dot.radiowaves.left.and.right" : "checkmark.circle"
    }

    var statusText: String {
        if isProbing { return "Searching…" }
        if isAdbConnected, let endpoint, endpoint.hasAdb { return endpoint.address }
        if isGattConnected { return "Connected" }
        if let endpoint { return endpoint.hasAdb ? endpoint.address : endpoint.ip }
        return "No Android yet"
    }

    var bluetoothText: String {
        switch bluetoothState {
        case .poweredOn: return "on"
        case .poweredOff: return "off"
        case .unauthorized: return "denied"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        default: return "unknown"
        }
    }

    var bluetoothOK: Bool { bluetoothState == .poweredOn }

    /// Clipboard list: freshest Android clip first, then de-duplicated history.
    var clipboardEntries: [ClipEntry] {
        var seen = Set<String>()
        var texts: [String] = []

        let candidates = ([phoneClipboard] + clipboardHistory)
        for raw in candidates {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if filterMacPushes && isMacPushed(text) {
                continue
            }
            guard seen.insert(text).inserted else { continue }
            texts.append(text)
        }

        return texts.enumerated().map { ClipEntry(id: $0.offset, text: $0.element) }
    }

    /// One chronological feed: text, links, and images share the same list and
    /// the same limit. The newest card is always first.
    var clipFeed: [ClipFeedItem] {
        var items: [ClipFeedItem] = []
        items.reserveCapacity(clipboardEntries.count + clipFeedImages.count)

        for (index, entry) in clipboardEntries.enumerated() {
            let date = clipTextDates[entry.text]
                ?? clipHistoryStamp.addingTimeInterval(-Double(index + 1) * 0.05)
            items.append(.text(entry.text, date: date))
        }
        items.append(contentsOf: clipFeedImages.map(ClipFeedItem.image))

        items.sort { lhs, rhs in
            if lhs.date == rhs.date { return lhs.id < rhs.id }
            return lhs.date > rhs.date
        }
        return Array(items.prefix(clipHistoryLimit))
    }

    // MARK: - Settings Commands

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLogin.set(enabled)
            launchAtLogin = LaunchAtLogin.isEnabled
            appendLog("login item \(launchAtLogin ? "on" : "off")")
        } catch {
            launchAtLogin = LaunchAtLogin.isEnabled
            errorText = "Login item: \(error.localizedDescription)"
            appendLog("login item error · \(error.localizedDescription)")
        }
    }

    func clearLog() {
        logs.removeAll()
        PersistentLogStore.shared.clear()
    }

    // MARK: - Handshake Results

    func handleReply(_ endpoint: Endpoint, rssi: Int, name: String?) {
        stopProbing()
        self.rssi = rssi

        if endpoint.isDiscovered {
            let keepExistingAdbPort = isAdbConnected
                && !endpoint.hasAdb
                && self.endpoint?.ip == endpoint.ip
                && self.endpoint?.hasAdb == true
            if !keepExistingAdbPort {
                self.endpoint = endpoint
            }
        }
        if let name, !name.isEmpty {
            self.deviceName = name
        }
        lastSync = Date()
        errorText = nil

        if endpoint.hasAdb {
            appendLog("found \(endpoint.address) · \(rssi) dBm")
            // ADB is independent of the BLE link: only the Auto ADB setting
            // starts a connection, and never on top of an on-demand session.
            if autoConnect, !isAdbConnected, !isAdbConnecting, !isOnDemandAdbBusy,
               !isAdbAutoConnectBlocked {
                adbConnect()
            }
        } else if endpoint.isDiscovered {
            appendLog("found \(endpoint.ip) · \(rssi) dBm")
            // Try the cached port for this phone's IP before asking the phone
            // to re-enable wireless ADB; a failed cached connect fetches fresh.
            if autoConnect, !isAdbConnected, !isAdbConnecting, !isOnDemandAdbBusy,
               !isAdbAutoConnectBlocked, usableCachedAdbEndpoint?.ip == endpoint.ip {
                adbConnect()
            }
        } else {
            appendLog("found Android · \(rssi) dBm")
        }
        // The discovery callback owns GATT connect for every probe, so no
        // second connect is started here (it queued duplicate completions).
    }

    func configureMockState(name: String = "Pixel 8 Pro", ip: String = "192.168.1.80", hasAdb: Bool = false) {
        self.bluetoothState = .poweredOn
        self.deviceName = name
        let ep = Endpoint(ip: ip, port: hasAdb ? 41929 : 0)
        self.endpoint = ep
        self.isGattConnected = true
        self.isAdbConnected = hasAdb
        self.adbState = hasAdb ? .active(ep) : .ready(ip: ip)
        self.batteryPct = 85
        self.isCharging = true
        self.ringerMode = .normal
        self.notificationCount = 3
        self.topApps = [
            TopAppInfo(hash: CborCodec.appHash16("com.whatsapp"), pkg: "com.whatsapp", label: "WhatsApp", versionCode: 1, foregroundMinutes: 142, interactions: 24, score: 120, enabled: true, pinned: true),
            TopAppInfo(hash: CborCodec.appHash16("org.telegram.messenger"), pkg: "org.telegram.messenger", label: "Telegram", versionCode: 1, foregroundMinutes: 88, interactions: 14, score: 70, enabled: true, pinned: false),
            TopAppInfo(hash: CborCodec.appHash16("com.instagram.android"), pkg: "com.instagram.android", label: "Instagram", versionCode: 1, foregroundMinutes: 64, interactions: 8, score: 40, enabled: true, pinned: false),
        ]
        self.notifHistory = [
            NotifEntry(id: UUID(), notifKey: "mock1", appHash: CborCodec.appHash16("com.whatsapp"), pkg: "com.whatsapp", appLabel: "WhatsApp", title: "John", body: "Are we still on for lunch?", senderName: "John", category: "msg", priority: 2, canReply: true, canMarkRead: true, imageKey: nil, contactHash: nil, timestamp: Date().addingTimeInterval(-120)),
            NotifEntry(id: UUID(), notifKey: "mock2", appHash: CborCodec.appHash16("org.telegram.messenger"), pkg: "org.telegram.messenger", appLabel: "Telegram", title: "Design Group", body: "Uploaded new assets", senderName: "Design Group", category: "msg", priority: 1, canReply: true, canMarkRead: true, imageKey: nil, contactHash: nil, timestamp: Date().addingTimeInterval(-600)),
        ]
    }

    /// Snapshot-only feed data so the Clip tab can be rendered without a Android.
    func seedMockClipboardFeed() {
        let now = Date()
        let texts = [
            "https://developer.apple.com/design/human-interface-guidelines/",
            "Meeting moved to 4:30 — see you in the studio",
            "adb connect 192.168.1.80:41929",
            "The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs.",
        ]
        clipboardHistory = texts
        phoneClipboard = texts[0]
        clipHistoryStamp = now
        clipTextDates = [:]
        for (index, text) in texts.enumerated() {
            clipTextDates[text] = now.addingTimeInterval(-Double(index) * 90 - 30)
        }
        clipFeedImages = [
            mockFeedImage(
                sha: "mock-image-1",
                date: now.addingTimeInterval(-45),
                dimensions: CGSize(width: 1440, height: 3120),
                byteCount: 1_820_000,
                tint: .systemTeal
            ),
            mockFeedImage(
                sha: "mock-image-2",
                date: now.addingTimeInterval(-240),
                dimensions: CGSize(width: 3024, height: 4032),
                byteCount: 3_400_000,
                tint: .systemIndigo
            ),
        ]
        clipHistoryLimit = 10
    }

    private func mockFeedImage(
        sha: String,
        date: Date,
        dimensions: CGSize,
        byteCount: Int,
        tint: NSColor
    ) -> ClipFeedImage {
        let side: CGFloat = 120
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        let rect = NSRect(x: 0, y: 0, width: side, height: side)
        let gradient = NSGradient(
            colors: [tint, tint.blended(withFraction: 0.55, of: .black) ?? tint]
        )
        gradient?.draw(in: rect, angle: -45)
        if let symbol = NSImage(
            systemSymbolName: "photo.on.rectangle.angled",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 42, weight: .regular)
        ) {
            let symbolRect = NSRect(
                x: (side - symbol.size.width) / 2,
                y: (side - symbol.size.height) / 2,
                width: symbol.size.width,
                height: symbol.size.height
            )
            symbol.draw(
                in: symbolRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 0.85
            )
        }
        image.unlockFocus()

        return ClipFeedImage(
            id: sha,
            fileURL: URL(fileURLWithPath: "/tmp/\(sha).png"),
            thumbnail: image,
            dimensions: dimensions,
            byteCount: byteCount,
            date: date
        )
    }

    /// Manual ADB step one: ask the Android for its wireless ADB IP and port.
    /// Leaves the transport alone so the next tap can connect.
    func fetchAdbEndpoint(isRetry: Bool = false) {
        requestAdbEndpoint(connectAfter: false, isRetry: isRetry)
    }

    /// Asks the Android to enable wireless ADB, then connects in the same step.
    /// Used by setup and the screen-on retry, which expect a live transport.
    func enableAdb(allowAdbRecovery: Bool = true, isRetry: Bool = false) {
        requestAdbEndpoint(connectAfter: true, allowAdbRecovery: allowAdbRecovery, isRetry: isRetry)
    }

    /// One request path for both manual steps. `connectAfter` only decides
    /// whether the returned endpoint becomes a connection or stays on screen.
    private func requestAdbEndpoint(
        connectAfter: Bool,
        allowAdbRecovery: Bool = true,
        isRetry: Bool = false
    ) {
        guard !isAdbConnecting else { return }
        isAdbConnecting = true
        isAdbFetching = !connectAfter
        isAdbHeldForScreenOn = false
        isAdbHeldFetchOnly = false
        errorText = nil
        if !isRetry {
            appendLog(connectAfter ? "requesting ADB from Android…" : "fetching ADB port from Android…")
        }

        ble.requestAdbPort { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let info):
                let resolvedIp = info.ip ?? self.endpoint?.ip
                self.appendLog("received ADB endpoint: \(resolvedIp ?? "?"):\(info.port)")
                guard let currentIp = resolvedIp, currentIp != "0.0.0.0", !currentIp.isEmpty else {
                    self.isAdbConnecting = false
                    self.isAdbFetching = false
                    self.errorText = "Android Wi-Fi IP missing — connect Android & Mac to same Wi-Fi"
                    self.appendLog("adb endpoint failed · Android Wi-Fi IP missing")
                    return
                }
                let updated = Endpoint(ip: currentIp, port: info.port)
                self.endpoint = updated
                if connectAfter {
                    self.adbConnect(allowRecovery: allowAdbRecovery)
                } else {
                    self.isAdbConnecting = false
                    self.isAdbFetching = false
                    self.appendLog("adb endpoint ready: \(updated.address) · tap Connect")
                }
            case .failure(let err):
                self.isAdbConnecting = false
                self.isAdbFetching = false
                let isSetupError: Bool
                switch self.adbState {
                case .noWifi, .noShizukuApp, .shizukuStopped, .shizukuNoPermission:
                    isSetupError = true
                default:
                    isSetupError = false
                }
                if !self.isPhoneScreenOn && self.isGattConnected && !isSetupError {
                    self.isAdbHeldForScreenOn = true
                    self.isAdbHeldFetchOnly = !connectAfter
                    self.errorText = nil
                    self.appendLog("adb waiting · Android screen off")
                    return
                }
                if !isRetry && !isSetupError {
                    self.retryAfterReconnect { [weak self] in
                        self?.requestAdbEndpoint(
                            connectAfter: connectAfter,
                            allowAdbRecovery: allowAdbRecovery,
                            isRetry: true
                        )
                    }
                }
                self.errorText = err.localizedDescription
                self.appendLog("adb request failed · \(err.localizedDescription)")
            }
        }
    }

    /// Explicitly connect GATT link to Android
    func connectGatt() {
        ble.ensureAdaptiveLink(timeout: 4) { [weak self] ok in
            self?.appendLog("auto gatt: \(ok ? "connected" : "failed")")
        }
    }

    func handleTimeout() {
        stopProbing()
        errorText = "Android did not answer in \(Int(timeout))s"
        appendLog("timeout · no reply")
    }

    func handlePhoneClipNotify(_ text: String) {
        guard !text.isEmpty else { return }
        phoneClipboard = text
        recordHistoryEntry(text)

        // Alert on incoming Android clipboard changes if enabled.
        if (isClipboardNotifyEnabled || isLinkNotifyEnabled), text != lastNotifiedClip {
            lastNotifiedClip = text
            notifyClipAlert(text, source: "Android")
        }
        guard isSmartAutoSync else { return }

        copyToMacPasteboard(text)
        clipSyncCount += 1
        lastSync = Date()
        let preview = text.count > 25 ? String(text.prefix(25)) + "…" : text
        appendLog("auto-synced from Android: \"\(preview)\"")
    }

    func stopProbing() {
        isProbing = false
        probeStarted = nil
    }

    // MARK: - Pasteboard Helpers

    func recordHistoryEntry(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var items = clipboardHistory.filter { $0 != trimmed }
        items.insert(trimmed, at: 0)
        clipboardHistory = Array(items.prefix(clipHistoryLimit))
        clipTextDates[trimmed] = Date()
        prefetchLinkPreviewIfNeeded(for: trimmed)
        trimFeedCaches()
    }

    /// Changes the feed size and tells the Android how many clips to keep. The
    /// Android persists the number, so its history survives a disconnected Mac.
    func setClipHistoryLimit(_ value: Int) {
        let clamped = min(50, max(5, value))
        guard clamped != clipHistoryLimit else { return }
        clipHistoryLimit = clamped
        defaults.set(clamped, forKey: Keys.clipHistoryLimit)
        clipboardHistory = Array(clipboardHistory.prefix(clamped))
        trimFeedCaches()
        if isNotifForwardEnabled {
            syncPhoneNotifSettings()
        } else {
            ble.writeNotifCommand(opcode: 0x06, body: ["clipLimit": clamped])
        }
        appendLog("clip history size \(clamped)")
    }

    /// Drops dates and image files that fell out of the feed's window.
    func trimFeedCaches() {
        let keep = Set(clipboardEntries.map(\.text))
        if clipTextDates.count > clipHistoryLimit * 2 {
            clipTextDates = clipTextDates.filter { keep.contains($0.key) }
        }
        guard clipFeedImages.count > clipHistoryLimit else { return }
        let removed = clipFeedImages.suffix(from: clipHistoryLimit)
        clipFeedImages = Array(clipFeedImages.prefix(clipHistoryLimit))
        for image in removed {
            try? FileManager.default.removeItem(at: image.fileURL)
        }
    }

    func copyToMacPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ble.markLocalPasteboardChange()
    }

    func copy(_ text: String?, label: String) {
        guard let text, !text.isEmpty else { return }
        copyToMacPasteboard(text)
        appendLog("copied \(label)")
    }

    func appendLog(_ text: String) {
        let entry = LogEntry(time: Date(), text: text)
        logs.append(entry)
        if logs.count > Self.maxLogLines {
            logs.removeFirst(logs.count - Self.maxLogLines)
        }
        PersistentLogStore.shared.log(text, time: entry.time)
    }
}
