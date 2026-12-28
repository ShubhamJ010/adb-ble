import AdbBleControl
import AppKit
import CoreBluetooth
import CryptoKit
import Foundation
import Network
import Observation

@Observable
class AppModelState {
    /// Opens the on-demand Settings window. Set once by the app delegate; nil
    /// in snapshot builds and tests.
    @ObservationIgnored var onOpenSettings: (() -> Void)?

    // MARK: - Published state: ADB
    var isProbing = false
    var probeStarted: Date?
    var deviceName: String?
    /// Paired phone being looked up by the device switcher, if any.
    var switchingDeviceIdentity: String?
    /// Short status line after a switch attempt (not found, fallback).
    var deviceSwitchNotice: String?
    @ObservationIgnored var switchFallbackWork: DispatchWorkItem?
    @ObservationIgnored var switchNoticeWork: DispatchWorkItem?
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
    /// The mirror window is owned by the app delegate, not by this model.
    /// Set once at launch: the CLI `mirror` command and the dock tile call
    /// it (open/close, with an optional single-app target package).
    @ObservationIgnored var mirrorWindowRequest: ((MirrorWindowRequest) -> Void)?
    @ObservationIgnored var onMirrorDisplayPower: ((Bool, TimeInterval) -> Void)?
    /// Mirror session sink for Mac copies detected while mirror-live
    /// routes them native instead of over BLE (set by the app delegate).
    @ObservationIgnored var onMirrorMacClip: ((String) -> Void)?
    var isMirrorLaunching = false
    var isMirrorLive = false
    var isAudioOnlyActive = false
    /// True while the mirror panel is pocketed (set by MirrorPanelController).
    var isMirrorPocketed = false
    var mirrorErrorText: String?
    var isStorageMounted = false
    /// Loopback WebDAV server up without a Finder mount (rclone over HTTP).
    var isStorageHeadless = false
    /// Loopback WebDAV serving in either mode (Finder mount or headless).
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
    var headlessSyncHistory: [HeadlessSyncRecord] = HeadlessSyncRecord.load()
    var folderSyncRules: [FolderSyncRule] = FolderSyncStore.load()
    var activeFolderSyncId: String?
    /// Ephemeral batch widget state shown in ActivityWidgetPanel while syncing or briefly after completion.
    var folderSyncBatch: FolderSyncBatch?
    // Mount plumbing: not UI state, so it stays out of observation.
    @ObservationIgnored var folderSyncWakeTask: Task<Void, Never>?
    @ObservationIgnored var folderSyncConnectTask: Task<Void, Never>?
    @ObservationIgnored var folderSyncBatchTask: Task<Void, Never>?
    @ObservationIgnored var folderSyncBannerTask: Task<Void, Never>?
    @ObservationIgnored var storageServer: WebDavServer?
    @ObservationIgnored var storageHostAlias: LocalBonjourHost?
    @ObservationIgnored var phoneFs: PhoneFs?
    @ObservationIgnored var storagePeakKey: String?
    @ObservationIgnored var storageIdleTimer: Timer?
    @ObservationIgnored var storageLastActivity = Date()
    @ObservationIgnored var storageSyncSettle: Task<Void, Never>?
    @ObservationIgnored var storageHeadlessAccessed = false
    @ObservationIgnored var storageSyncNotifiedComplete = false
    /// Bumped by every mount and unmount. An in-flight mount compares it after
    /// each suspension so a replaced attempt stops its listener instead of
    /// leaving a second mount pointing at an orphaned server.
    @ObservationIgnored var storageEpoch = 0

    // MARK: - Published state: Mac -> Android video stream
    /// File name currently offered/as streaming to the phone; nil = idle.
    var activeStreamName: String?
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
    var macMediaState: PhoneMediaState?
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
    /// A share manifest arrived while a transfer was active; consumed
    /// when the transfer ends so the incoming batch is not lost.
    @ObservationIgnored var deferredShareManifest = false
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
    var phoneClipboard: String = ""
    var clipboardHistory: [String] = []
    var isClipOperating = false
    var isRefreshing = false
    var clipSyncCount = 0
    var isGattConnected = false
    /// How long the phone and Mac keep clipboard items (24...168 hours).
    var clipRetentionHours: Int = ClipConstants.defaultRetentionHours
    /// Unified store rows backing the clip feed, newest first.
    var clipRecords: [MacClipRecord] = []
    /// Feed item id -> record, used to resolve masked sensitive clips on copy.
    var clipRecordLookupByFeedID: [String: MacClipRecord] = [:]
    /// Images in the feed (metadata + thumbnail cache over `clipRecords`).
    var clipFeedImages: [ClipFeedImage] = []
    /// When each text clip entered the feed, so text and images merge in order.
    var clipTextDates: [String: Date] = [:]
    /// Anchor for history entries the Mac has not seen arrive live.
    var clipHistoryStamp = Date()
    @ObservationIgnored var clipDeltaInFlight = false
    @ObservationIgnored var clipImageFetchTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var clipThumbFetchTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var clipThumbFailedShas: Set<String> = []
    @ObservationIgnored var clipThumbPendingShas: [(sha: String, recordID: Int64?)] = []
    @ObservationIgnored var clipThumbNetworkInFlight = 0

    // MARK: - Published state: Image Clipboard
    var phoneClipboardImageURL: URL?
    var lastSyncedImageSha256: String?
    /// SHA of the image being downloaded. A newer one cancels the task, so an
    /// out-of-order finish can't overwrite the clipboard with a stale image.
    var inFlightImageSha256: String?
    /// Bumped on main thread whenever `LinkPreviewCache` finishes caching a URL.
    var linkPreviewEpoch = 0
    /// One clip held back while the Android screen is off: text or image bytes.
    var heldPhoneClip: HeldPhoneClip?
    /// An ADB request waiting for the Android screen to wake.
    var isAdbHeldForScreenOn = false
    /// The held request was the fetch step, not a connect. Resumes the same step.
    var isAdbHeldFetchOnly = false
    var topAppLimit: Int = 5
    var isTopAppsNotifEnabled: Bool = true
    var mirrorTopAppLimit: Int = 10
    var mirrorLaunchCounts: [String: Int] = [:]
    var pinnedMirrorPackages: Set<String> = []
    var topApps: [TopAppInfo] = []
    var phoneInstalledApps: [PhoneInstalledApp] = []
    @ObservationIgnored var installedAppsVersion: String?
    @ObservationIgnored var isSyncingInstalledApps = false
    var notifHistory: [NotifEntry] = []
    var persistNotifWork: DispatchWorkItem?
    var notifFilterAppHash: UInt16? = nil
    var notifShowAll = false
    var otherActiveNotifs: [NotifEntry] = []
    var isLoadingOtherNotifs = false
    @ObservationIgnored var otherNotifsTask: Task<Void, Never>?
    var isPhoneScreenOn = false
    /// True once a screen state arrived this link; `isPhoneScreenOn` alone
    /// can't distinguish "off" from "not yet known" (CLI `status.screenOn`).
    var phoneScreenStateKnown = false
    var isPhoneLocked = false
    var phoneLockStateKnown = false
    /// Frontmost / previous distinct package from CB07 telemetry (nil
    /// without phone Usage Access). Exposed via CLI `status`.
    var phoneForegroundApp: String?
    var phonePreviousApp: String?
    /// Top 10 most-used launchable apps from CB07 usage telemetry.
    var phoneTopUsedApps: [PhoneUsedApp] = []
    /// Package the dock tile opens in single-app mirror mode (foreground,
    /// else previous, filtered); nil falls back to full-display mirror.
    var phoneNotifPermGranted = true
    var phoneUsagePermGranted = true
    /// Android `NotificationManager` interruption filter (1 = ALL).
    var phoneDndFilter = 1
    /// True for PRIORITY (2), NONE (3), and ALARMS (4) — every DND mode.
    var activeCall: PhoneCallState?
    #if DEBUG
    /// True while `activeCall` is the Settings preview stub, so Accept/Decline
    /// stay local instead of writing the BLE call command to the phone.
    var isStubCall = false
    #endif
    var mediaState: PhoneMediaState?
    /// Incremented when cached app icons finish downloading so SwiftUI re-reads IconCache.
    var iconCacheEpoch = 0
    /// Temporary menubar badge count; auto-clears after 20s or when opening the notifications panel.
    var menuBarNotificationCount = 0
    var menuBarNotificationTask: Task<Void, Never>?
    var appSounds: [String: String] = [:]

    // MARK: - Published state: Device telemetry
    /// Battery percentage last read from the Android, `nil` before the first read.
    var batteryPct: Int?
    /// Whether the Android is charging / plugged in.
    var isCharging = false
    /// Recent battery readings for the Device card charge ETA and drain
    /// rate. Mac-side only, fed from CB07 telemetry in `applyTelemetry`.
    var batteryTrend = BatteryTrendTracker()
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
    /// Cached Material You wallpaper palette from the phone, updated on change.
    var phoneTheme: PhoneTheme?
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
    var reconnectWork: DispatchWorkItem?
    var linkGeneration = 0
    /// One operation replayed after the link comes back, so a timeout does not
    /// force the user to press the button again. Budget resets on each drop.
    var pendingReconnectRetry: (() -> Void)?
    var reconnectRetryBudget = 0
    /// Keeps App Nap from throttling the reconnect timers while a live link is wanted.
    var activityToken: NSObjectProtocol?
    /// Live share state for Settings. Nil URL = not serving.
    var macSharePublicURL: String?
    /// Last start failure, shown in the endpoint row until a start succeeds.
    var macShareLastError: String?
    @ObservationIgnored var macShareServer: WebDavServer?
    @ObservationIgnored var macShareStarting = false
    @ObservationIgnored var macShareBindIP: String?
    /// Last LAN IP pushed to the phone (CB06 0x1B). A start whose IP differs
    /// re-pushes, so a DHCP change while disconnected still lands the new
    /// Copy Host card on the next connect — the fixed-IP bookmark in a
    /// third-party file manager is otherwise stale forever (ADR-010).
    @ObservationIgnored var macShareLastPushedHost: String?
    @ObservationIgnored let macSharePathMonitor = NWPathMonitor()
    @ObservationIgnored var macShareEpoch = 0
    /// Lock-screen gate read on the WebDAV queue; lock-protected because
    /// AppModel state itself is main-thread only.
    @ObservationIgnored let macShareGate = MacShareGate()
    let ble = BleLink()
    /// GATT wait for on-demand ADB port fetch/close. Production default 8s;
    /// tests shrink it so a missing radio fails fast instead of burning CI time.
    var adbPortBleTimeout: TimeInterval = 8
}
