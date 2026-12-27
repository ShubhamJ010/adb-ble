import AdbBleControl
import AppKit
import CoreBluetooth
import CryptoKit
import Foundation
import Network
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

/// Window request from the dock tile or CLI: open/close, with an optional
/// single-app package target (nil = classic full-display mirror).
struct MirrorWindowRequest: Equatable {
    let open: Bool
    let targetPackage: String?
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
        static let clipRetentionHours = "clipRetentionHours"
        static let autoSyncScreenshots = "autoSyncScreenshots"
        static let phoneTheme = "phoneTheme"
        static let mirrorHoverFocus = "mirrorHoverFocus"
        static let mirrorScreenOff = "mirrorScreenOff"
        static let mirrorAlwaysOnTop = "mirrorAlwaysOnTop"
        static let mirrorMicForwarding = "mirrorMicForwarding"
        static let mirrorCloseAppOnExit = "mirrorCloseAppOnExit"
        static let mirrorDockIcon = "mirrorDockIcon"
        static let mirrorQuality = "mirrorQuality"
        static let mirrorSize = "mirrorSize"
        static let mirrorAutoPocket = "mirrorAutoPocket"
        static let mirrorPocketAlways = "mirrorPocketAlways"
        static let mirrorAutoPocketDelay = "mirrorAutoPocketDelay"
        static let mirrorPocketAutoHide = "mirrorPocketAutoHide"
        static let mirrorPocketAutoHideDelay = "mirrorPocketAutoHideDelay"
        static let mirrorScreenshotFolder = "mirrorScreenshotFolder"
        static let mirrorScreenshotCustomPath = "mirrorScreenshotCustomPath"
        static let mirrorScreenshotReveal = "mirrorScreenshotReveal"
        static let mirrorUsageSeen = "mirrorUsageSeen"
        static let notifForwardEnabled = "notifForwardEnabled"
        static let screenGateEnabled = "screenGateEnabled"
        static let dndSyncEnabled = "dndSyncEnabled"
        static let showSoundProfileBadge = "showSoundProfileBadge"
        static let quietHoursEnabled = "quietHoursEnabled"
        static let quietStartHour = "quietStartHour"
        static let quietEndHour = "quietEndHour"
        static let appSounds = "appSounds"
        static let notifHistory = "notifHistory"
        static let topAppLimit = "topAppLimit"
        static let topAppsNotifEnabled = "topAppsNotifEnabled"
        static let mirrorTopAppsEnabled = "mirrorTopAppsEnabled"
        static let mirrorTopAppLimit = "mirrorTopAppLimit"
        static let mirrorLaunchCounts = "mirrorLaunchCounts"
        static let pinnedMirrorPackages = "pinnedMirrorPackages"
        static let spotlightAppsEnabled = "spotlightAppsEnabled"
        static let autoAcceptShares = "autoAcceptShares"
        static let autoMountStorage = "autoMountStorage"
        static let headlessSyncNotify = "headlessSyncNotifyEnabled"
        static let folderSyncAutoOpen = "folderSyncAutoOpenEnabled"
        static let headlessIdleMinutes = "headlessIdleMinutes"
        static let headlessSettleSeconds = "headlessSettleSeconds"
        static let installSharedApks = "installSharedApks"
        static let previewReceivedFiles = "previewReceivedFiles"
        static let autoCopySharedImage = "autoCopySharedImage"
        static let aiAgentControlEnabled = "aiAgentControlEnabled"
        static let autoVideoHandover = "autoVideoHandover"
        static let streamOfferTTLMinutes = "streamOfferTTLMinutes"
        static let streamIdleMinutes = "streamIdleMinutes"
        static let streamCancelOnResume = "streamCancelOnResume"
        static let streamSendResumePos = "streamSendResumePos"
        static let macMediaMirror = "macMediaMirrorEnabled"
        static let phoneMediaMirror = "phoneMediaMirrorEnabled"
        static let phoneNowPlayingBridge = "phoneNowPlayingBridgeEnabled"
        static let macShareEnabled = "macShareEnabled"
        static let macShareReadOnly = "macShareReadOnly"
        static let macShareRequireUnlocked = "macShareRequireUnlocked"
        static let macShareScope = "macShareScope"
        static let macShareCustomPath = "macShareCustomPath"
        static let macShareToken = "macShareToken"
        static let macSharePort = "macSharePort"
        static let useLiveActivitiesForPills = "useLiveActivitiesForPills"
    }

    // MARK: - Navigation

    /// Notifications panel expanded from the device notification pill.
    var isNotificationsPresented = false {
        didSet {
            if isNotificationsPresented {
                clearMenuBarNotifications()
            }
        }
    }
    /// Opens the on-demand Settings window. Set once by the app delegate; nil
    /// in snapshot builds and tests.
    @ObservationIgnored var onOpenSettings: (() -> Void)?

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

    func setMirrorLive(_ live: Bool) {
        guard live != isMirrorLive else { return }
        isMirrorLive = live
        ble.reportMirrorState(live)
        // Native scrcpy clipboard owns sync while live (ADR-0014); BLE
        // auto-sync pauses and resumes when the mirror stops.
        ble.setMirrorClipboardPaused(live)
        appendLog(live ? "mirror live · clipboard native (BLE auto-sync paused)" : "mirror stopped · BLE clipboard auto-sync resumed")
    }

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
    static let streamOfferTTLOptions = [1, 2, 5, 10]
    static let streamIdleOptions = [2, 5, 10, 15, 30]

    /// Minutes before an untapped stream offer auto-closes.
    var streamOfferTTLMinutes: Int = 2 {
        didSet {
            defaults.set(streamOfferTTLMinutes, forKey: Keys.streamOfferTTLMinutes)
        }
    }
    /// Minutes after the last GET before an active stream server stops.
    var streamIdleMinutes: Int = 5 {
        didSet {
            defaults.set(streamIdleMinutes, forKey: Keys.streamIdleMinutes)
        }
    }
    /// Clear an untapped auto offer if Mac resumes playback.
    var streamCancelOnResume: Bool = true {
        didSet {
            defaults.set(streamCancelOnResume, forKey: Keys.streamCancelOnResume)
        }
    }
    /// Include current playback timestamp for local streams and copied browser links.
    var streamSendResumePos: Bool = true {
        didSet {
            defaults.set(streamSendResumePos, forKey: Keys.streamSendResumePos)
        }
    }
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

    /// Mirror window focus mode: true = focus/wake on hover, false = click to focus.
    var isMirrorHoverFocusEnabled: Bool {
        didSet {
            defaults.set(isMirrorHoverFocusEnabled, forKey: Keys.mirrorHoverFocus)
        }
    }
    /// Keep physical phone display dark (`SET_DISPLAY_POWER(0)`) while mirroring.
    var isMirrorScreenOffEnabled: Bool {
        didSet {
            defaults.set(isMirrorScreenOffEnabled, forKey: Keys.mirrorScreenOff)
            if isMirrorLive && !isMirrorPocketed && isGattConnected {
                onMirrorDisplayPower?(!isMirrorScreenOffEnabled, 0)
            }
        }
    }
    /// Keep mirror window above normal windows (`.floating` vs `.normal`).
    var isMirrorAlwaysOnTop: Bool {
        didSet {
            defaults.set(isMirrorAlwaysOnTop, forKey: Keys.mirrorAlwaysOnTop)
        }
    }
    /// Send the Mac microphone to the phone's microphone input while mirroring.
    /// Applies when a mirror session starts.
    var isMirrorMicForwardingEnabled: Bool {
        didSet {
            defaults.set(isMirrorMicForwardingEnabled, forKey: Keys.mirrorMicForwarding)
        }
    }
    /// Single-app mirror: close the app when the mirror closes instead of
    /// moving its task back to the phone's main display. Default on.
    var isMirrorCloseAppOnExitEnabled: Bool {
        didSet {
            defaults.set(isMirrorCloseAppOnExitEnabled, forKey: Keys.mirrorCloseAppOnExit)
        }
    }
    /// Single-app mirror: show the mirrored app's icon in the Dock. Default
    /// off — with it off the app stays menu-bar only during any mirror.
    var isMirrorDockIconEnabled: Bool {
        didSet {
            defaults.set(isMirrorDockIconEnabled, forKey: Keys.mirrorDockIcon)
        }
    }
    /// Stream quality mode: `"auto"`, `"high"`, or `"saver"`.
    var mirrorQualityRaw: String {
        didSet {
            defaults.set(mirrorQualityRaw, forKey: Keys.mirrorQuality)
        }
    }
    /// Window height preset: `"s"` (440), `"m"` (540), or `"l"` (660).
    var mirrorSizeRaw: String {
        didSet {
            defaults.set(mirrorSizeRaw, forKey: Keys.mirrorSize)
        }
    }
    /// On macOS 27.3+, prefer Live Activities for calls & transfers instead of
    /// the built-in widgets popover (`⌃⌘W`). Pre-27.3 always uses widgets.
    var useLiveActivitiesForPills: Bool {
        didSet {
            defaults.set(useLiveActivitiesForPills, forKey: Keys.useLiveActivitiesForPills)
        }
    }

    var usesLiveActivities: Bool {
        #if NO_LIVE_ACTIVITIES
        return false
        #else
        if #available(macOS 27.3, *) {
            return useLiveActivitiesForPills
        }
        return false
        #endif
    }

    var mirrorWindowHeight: CGFloat {
        switch mirrorSizeRaw {
        case "s": return 440
        case "l": return 660
        default: return 540
        }
    }

    /// Pocket after 15 s asleep; unpocketing wakes it.
    var isMirrorAutoPocketEnabled: Bool {
        didSet {
            defaults.set(isMirrorAutoPocketEnabled, forKey: Keys.mirrorAutoPocket)
        }
    }

    /// Open the mirror pocketed at launch; the Mirror button removes it.
    var isMirrorPocketAlwaysEnabled: Bool {
        didSet {
            defaults.set(isMirrorPocketAlwaysEnabled, forKey: Keys.mirrorPocketAlways)
        }
    }

    /// Seconds asleep before auto pocket starts. Default 15.
    var mirrorAutoPocketDelay: Int {
        didSet {
            defaults.set(mirrorAutoPocketDelay, forKey: Keys.mirrorAutoPocketDelay)
        }
    }
    static let mirrorAutoPocketDelayOptions = [15, 30, 60, 120]

    /// Auto-hide the pocket wedge after idle time; moving the mouse near that screen edge reveals it.
    var isMirrorPocketAutoHideEnabled: Bool {
        didSet {
            defaults.set(isMirrorPocketAutoHideEnabled, forKey: Keys.mirrorPocketAutoHide)
        }
    }

    /// Seconds idle before the pocket wedge auto-hides. Default 5.
    var mirrorPocketAutoHideDelay: Int {
        didSet {
            defaults.set(mirrorPocketAutoHideDelay, forKey: Keys.mirrorPocketAutoHideDelay)
        }
    }
    static let mirrorPocketAutoHideDelayOptions = [3, 5, 10, 15, 30]

    /// Save location for `⌃⌘S` mirror screenshots.
    enum MirrorScreenshotFolder: String, CaseIterable, Identifiable {
        case system
        case desktop
        case downloads
        case custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .system: return "Screenshot folder"
            case .desktop: return "Desktop"
            case .downloads: return "Downloads"
            case .custom: return "Custom"
            }
        }
    }

    var mirrorScreenshotFolderRaw: String {
        didSet {
            defaults.set(mirrorScreenshotFolderRaw, forKey: Keys.mirrorScreenshotFolder)
        }
    }

    var mirrorScreenshotCustomPath: String? {
        didSet {
            if let path = mirrorScreenshotCustomPath {
                defaults.set(path, forKey: Keys.mirrorScreenshotCustomPath)
            } else {
                defaults.removeObject(forKey: Keys.mirrorScreenshotCustomPath)
            }
        }
    }

    /// Reveal a saved screenshot in Finder after capture.
    var isMirrorScreenshotRevealEnabled: Bool {
        didSet {
            defaults.set(isMirrorScreenshotRevealEnabled, forKey: Keys.mirrorScreenshotReveal)
        }
    }

    var mirrorScreenshotFolder: MirrorScreenshotFolder {
        MirrorScreenshotFolder(rawValue: mirrorScreenshotFolderRaw) ?? .system
    }

    /// Resolved screenshot folder. Missing custom folders fall back to macOS.
    var mirrorScreenshotDirectory: URL {
        switch mirrorScreenshotFolder {
        case .system:
            return MirrorSession.macScreenshotDirectory()
        case .desktop:
            return Self.existingDirectory(
                FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first)
                ?? MirrorSession.macScreenshotDirectory()
        case .downloads:
            return Self.existingDirectory(
                FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first)
                ?? MirrorSession.macScreenshotDirectory()
        case .custom:
            if let raw = mirrorScreenshotCustomPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                let expanded = (raw as NSString).expandingTildeInPath
                return Self.existingDirectory(URL(fileURLWithPath: expanded, isDirectory: true))
                    ?? MirrorSession.macScreenshotDirectory()
            }
            return MirrorSession.macScreenshotDirectory()
        }
    }

    private static func existingDirectory(_ url: URL?) -> URL? {
        guard let url else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue else { return nil }
        return url
    }

    /// One step through the window size presets (-1 smaller, +1 larger).
    static func resizedMirrorSizeRaw(_ raw: String, direction: Int) -> String {
        let order = ["s", "m", "l"]
        guard let index = order.firstIndex(of: raw) else { return "m" }
        let next = min(max(index + direction, 0), order.count - 1)
        return order[next]
    }

    var isMirrorLowPower: Bool {
        switch mirrorQualityRaw {
        case "saver": return true
        case "high": return false
        default:
            guard let pct = batteryPct else { return false }
            return !isCharging && pct <= 20
        }
    }
    /// Mac Now Playing mirrored to the phone; nil = nothing to mirror.
    var macMediaState: PhoneMediaState?
    var isMacMediaMirrorEnabled: Bool {
        didSet {
            defaults.set(isMacMediaMirrorEnabled, forKey: Keys.macMediaMirror)
            applyMacMediaMirrorState()
            appendLog("mac media mirror \(isMacMediaMirrorEnabled ? "on" : "off")")
        }
    }
    /// Mirror Android playback into the Mac app panel. On by default.
    var isPhoneMediaMirrorEnabled: Bool = true {
        didSet {
            defaults.set(isPhoneMediaMirrorEnabled, forKey: Keys.phoneMediaMirror)
            if !isPhoneMediaMirrorEnabled {
                mediaState = nil
                MacNowPlayingBridge.shared.clear()
            }
            appendLog("phone media mirror \(isPhoneMediaMirrorEnabled ? "on" : "off")")
        }
    }
    /// Expose Android playback to macOS Control Center / media keys. On by default.
    var isPhoneNowPlayingBridgeEnabled: Bool = true {
        didSet {
            defaults.set(isPhoneNowPlayingBridgeEnabled, forKey: Keys.phoneNowPlayingBridge)
            if isPhoneNowPlayingBridgeEnabled, let mediaState, isPhoneMediaMirrorEnabled {
                MacNowPlayingBridge.shared.update(media: mediaState)
            } else if !isPhoneNowPlayingBridgeEnabled {
                MacNowPlayingBridge.shared.clear()
            }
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

    /// Automatically download files shared while the phone link is up, instead
    /// of asking Accept/Reject in the pill first.
    var isAutoAcceptSharesEnabled: Bool {
        didSet { defaults.set(isAutoAcceptSharesEnabled, forKey: Keys.autoAcceptShares) }
    }

    /// Mount the phone's `/sdcard` in Finder automatically when BLE connects.
    static let headlessIdleOptions = [5, 10, 15, 30, 60]
    static let headlessSettleOptions = [3, 5, 10, 15]

    /// Show macOS notifications for headless WebDAV/rclone sync events.
    var isHeadlessSyncNotifyEnabled: Bool = true {
        didSet {
            defaults.set(isHeadlessSyncNotifyEnabled, forKey: Keys.headlessSyncNotify)
        }
    }
    /// Automatically open the menu bar widgets popup when a folder sync starts.
    var isFolderSyncAutoOpenEnabled: Bool = false {
        didSet {
            defaults.set(isFolderSyncAutoOpenEnabled, forKey: Keys.folderSyncAutoOpen)
        }
    }
    /// Minutes of inactivity before a headless WebDAV server stops itself.
    var headlessIdleMinutes: Int = 30 {
        didSet {
            defaults.set(headlessIdleMinutes, forKey: Keys.headlessIdleMinutes)
        }
    }
    /// Seconds of quiet after the last transfer before a headless sync finishes.
    var headlessSettleSeconds: Int = 5 {
        didSet {
            defaults.set(headlessSettleSeconds, forKey: Keys.headlessSettleSeconds)
        }
    }
    var isAutoMountStorageEnabled: Bool {
        didSet { defaults.set(isAutoMountStorageEnabled, forKey: Keys.autoMountStorage) }
    }

    /// Offer a one-tap install after sending an `.apk` to the phone.
    var isInstallSharedApksEnabled: Bool {
        didSet { defaults.set(isInstallSharedApksEnabled, forKey: Keys.installSharedApks) }
    }

    /// Open a shared image or PDF in Quick Look when it lands.
    var isPreviewReceivedFilesEnabled: Bool {
        didSet { defaults.set(isPreviewReceivedFilesEnabled, forKey: Keys.previewReceivedFiles) }
    }

    /// Copy a single shared image (<= 12 MB) from Android to clipboard instead of Downloads.
    var isAutoCopySharedImageEnabled: Bool {
        didSet {
            defaults.set(isAutoCopySharedImageEnabled, forKey: Keys.autoCopySharedImage)
            ble.writeNotifCommand(opcode: 0x06, body: ["autoCopySharedImage": isAutoCopySharedImageEnabled])
        }
    }

    // MARK: - Published state: Clipboard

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
    @ObservationIgnored var inFlightImageTask: Task<Void, Never>?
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
            ble.setPasteboardNotificationEnabled(isClipboardNotifyEnabled)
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

    var showSoundProfileBadge: Bool {
        didSet { defaults.set(showSoundProfileBadge, forKey: Keys.showSoundProfileBadge) }
    }

    var isQuietHoursEnabled: Bool {
        didSet {
            defaults.set(isQuietHoursEnabled, forKey: Keys.quietHoursEnabled)
            if !isInQuietHours {
                PhoneNotificationBanners.shared.flushQuietQueueIfNeeded(inQuietHours: false)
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
    var isTopAppsNotifEnabled: Bool = true
    var isMirrorTopAppsEnabled: Bool = true {
        didSet { defaults.set(isMirrorTopAppsEnabled, forKey: Keys.mirrorTopAppsEnabled) }
    }
    var mirrorTopAppLimit: Int = 10
    var mirrorLaunchCounts: [String: Int] = [:]
    var pinnedMirrorPackages: Set<String> = []

    struct MirroredAppEntry: Identifiable, Equatable {
        let package: String
        let label: String
        let count: Int
        let isPinned: Bool
        var id: String { package }
    }

    func setMirrorTopAppLimit(_ limit: Int) {
        let clamped = min(12, max(1, limit))
        guard clamped != mirrorTopAppLimit else { return }
        mirrorTopAppLimit = clamped
        defaults.set(clamped, forKey: Keys.mirrorTopAppLimit)
    }

    func recordMirrorLaunch(_ pkg: String) {
        guard !pkg.isEmpty else { return }
        mirrorLaunchCounts[pkg, default: 0] += 1
        defaults.set(mirrorLaunchCounts, forKey: Keys.mirrorLaunchCounts)
    }

    func resetMirrorAppStats(_ pkg: String) {
        guard !pkg.isEmpty else { return }
        mirrorLaunchCounts.removeValue(forKey: pkg)
        pinnedMirrorPackages.remove(pkg)
        defaults.set(mirrorLaunchCounts, forKey: Keys.mirrorLaunchCounts)
        defaults.set(Array(pinnedMirrorPackages), forKey: Keys.pinnedMirrorPackages)
    }

    func togglePinMirrorApp(_ pkg: String) {
        guard !pkg.isEmpty else { return }
        if pinnedMirrorPackages.contains(pkg) {
            pinnedMirrorPackages.remove(pkg)
        } else {
            pinnedMirrorPackages.insert(pkg)
        }
        defaults.set(Array(pinnedMirrorPackages), forKey: Keys.pinnedMirrorPackages)
    }

    /// Top mirrored apps. Pinned apps are placed first and count inside `limit`.
    func topMirroredApps(limit: Int? = nil) -> [MirroredAppEntry] {
        let cap = limit ?? mirrorTopAppLimit
        guard cap > 0 else { return [] }
        let allPackages = Set(mirrorLaunchCounts.keys).union(pinnedMirrorPackages)
        let entries = allPackages.map { pkg -> MirroredAppEntry in
            let label = phoneInstalledApps.first(where: { $0.pkg == pkg })?.label
                ?? topApps.first(where: { $0.pkg == pkg })?.label
                ?? phoneTopUsedApps.first(where: { $0.package == pkg })?.label
                ?? BatteryStatusText.shortAppName(forPackage: pkg)
            return MirroredAppEntry(
                package: pkg,
                label: label,
                count: mirrorLaunchCounts[pkg] ?? 0,
                isPinned: pinnedMirrorPackages.contains(pkg)
            )
        }
        let sorted = entries.sorted { a, b in
            if a.isPinned != b.isPinned { return a.isPinned }
            if a.count != b.count { return a.count > b.count }
            return a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
        }
        return Array(sorted.prefix(cap))
    }
    var isSpotlightAppsEnabled: Bool = true {
        didSet {
            defaults.set(isSpotlightAppsEnabled, forKey: Keys.spotlightAppsEnabled)
            if isSpotlightAppsEnabled {
                if isGattConnected {
                    SpotlightAppIndexer.shared.sync(apps: phoneInstalledApps, deviceName: deviceName ?? "Android")
                    if phoneInstalledApps.isEmpty { syncInstalledApps() }
                }
            } else {
                SpotlightAppIndexer.shared.clear()
            }
        }
    }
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
    var mirrorTargetPackage: String? {
        MirrorTarget.resolve(
            foreground: phoneForegroundApp,
            previous: phonePreviousApp)
    }
    /// Display label for the single-app mirror target (topApps, else short name).
    var mirrorTargetLabel: String? {
        mirrorTargetPackage.map(appLabel(forPackage:))
    }

    /// Human-readable label for a package, checking usage stats and notification apps first.
    func appLabel(forPackage package: String) -> String {
        phoneTopUsedApps.first(where: { $0.package == package })?.label
            ?? topApps.first(where: { $0.pkg == package })?.label
            ?? BatteryStatusText.shortAppName(forPackage: package)
    }
    var phoneNotifPermGranted = true
    var phoneUsagePermGranted = true
    var phoneHttpPort = 0 {
        didSet {
            if phoneHttpPort > 0 && oldValue != phoneHttpPort && phoneInstalledApps.isEmpty {
                syncInstalledApps()
            }
        }
    }
    /// Android `NotificationManager` interruption filter (1 = ALL).
    var phoneDndFilter = 1
    /// True for PRIORITY (2), NONE (3), and ALARMS (4) — every DND mode.
    var isPhoneDndOn: Bool {
        phoneDndFilter == 2 || phoneDndFilter == 3 || phoneDndFilter == 4
    }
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

    /// Local Unix socket (`control.sock`, mode 0600) for AI agents & CLI; enabled by default.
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

    // MARK: - Dependencies

    let ble = BleLink()
    /// GATT wait for on-demand ADB port fetch/close. Production default 8s;
    /// tests shrink it so a missing radio fails fast instead of burning CI time.
    var adbPortBleTimeout: TimeInterval = 8
    let adb: AdbRunning
    let setup: SetupCoordinator
    let defaults: UserDefaults
    @ObservationIgnored let clipStore: MacClipStore
    /// Global shortcut bindings, shared by the background process and the
    /// on-demand Settings window.
    let shortcuts: ShortcutStore
    let adbEndpointCacheURL: URL
    /// Last phone-reported ADB endpoint, loaded from `adbEndpointCacheURL` at
    /// launch so Connect/Auto ADB can try it before asking the phone again.
    @ObservationIgnored var cachedAdbEndpoint: Endpoint?
    static let maxLogLines = 25

    init(
        adb: AdbRunning = AdbRunner(),
        defaults: UserDefaults = .standard,
        startsControlServer: Bool = true,
        adbEndpointCacheURL: URL = AdbEndpointCache.defaultURL,
        clipStore: MacClipStore? = nil
    ) {
        let storedRetention = defaults.object(forKey: Keys.clipRetentionHours) as? Int
            ?? ClipConstants.defaultRetentionHours
        let initialRetention = MacClipStore.clampRetention(storedRetention)
        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
        let usePersistentStore = startsControlServer && !runningTests
        self.clipStore = clipStore ?? MacClipStore(
            inMemory: !usePersistentStore,
            retentionHours: initialRetention
        )
        self.adb = adb
        self.defaults = defaults
        self.shortcuts = ShortcutStore(defaults: defaults)
        self.adbEndpointCacheURL = adbEndpointCacheURL
        cachedAdbEndpoint = AdbEndpointCache.load(from: adbEndpointCacheURL)
        phoneTheme = PhoneTheme.loadCached(from: defaults, key: Keys.phoneTheme)
        self.setup = SetupCoordinator(adb: adb, defaults: defaults)
        defaults.register(defaults: [
            Keys.linkNotify: true,
            Keys.linkPreviews: true,
            Keys.syncClipboardImages: true,
            Keys.autoGattConnect: true,
            Keys.autoConnect: false,
            Keys.autoUpdatePhoneApp: true,
            Keys.autoAcceptShares: true,
            Keys.autoMountStorage: false,
            Keys.headlessSyncNotify: true,
            Keys.folderSyncAutoOpen: false,
            Keys.headlessIdleMinutes: 30,
            Keys.headlessSettleSeconds: 5,
            Keys.installSharedApks: true,
            Keys.previewReceivedFiles: true,
            Keys.autoCopySharedImage: false,
            Keys.aiAgentControlEnabled: true,
            Keys.autoVideoHandover: false,
            Keys.streamOfferTTLMinutes: 2,
            Keys.streamIdleMinutes: 5,
            Keys.streamCancelOnResume: true,
            Keys.streamSendResumePos: true,
            Keys.macMediaMirror: false,
            Keys.phoneMediaMirror: true,
            Keys.phoneNowPlayingBridge: true,
            Keys.mirrorHoverFocus: true,
            Keys.mirrorScreenOff: true,
            Keys.mirrorAlwaysOnTop: true,
            Keys.mirrorMicForwarding: false,
            Keys.mirrorCloseAppOnExit: true,
            Keys.mirrorDockIcon: false,
            Keys.mirrorQuality: "auto",
            Keys.mirrorSize: "m",
            Keys.mirrorAutoPocket: true,
            Keys.mirrorPocketAlways: false,
            Keys.mirrorAutoPocketDelay: 15,
            Keys.mirrorPocketAutoHide: true,
            Keys.mirrorPocketAutoHideDelay: 5,
            Keys.mirrorScreenshotFolder: MirrorScreenshotFolder.system.rawValue,
            Keys.mirrorScreenshotReveal: false,
            Keys.macShareEnabled: false,
            Keys.macShareReadOnly: true,
            Keys.macShareRequireUnlocked: true,
            Keys.macSharePort: 52811,
            Keys.useLiveActivitiesForPills: true
        ])
        useLiveActivitiesForPills = defaults.object(forKey: Keys.useLiveActivitiesForPills) as? Bool ?? true
        autoConnect = defaults.bool(forKey: Keys.autoConnect)
        aiAgentControlEnabled = defaults.bool(forKey: Keys.aiAgentControlEnabled)
        isAutoVideoHandoverEnabled = defaults.bool(forKey: Keys.autoVideoHandover)
        let savedOfferTTL = defaults.integer(forKey: Keys.streamOfferTTLMinutes)
        streamOfferTTLMinutes = Self.streamOfferTTLOptions.contains(savedOfferTTL) ? savedOfferTTL : 2
        let savedIdle = defaults.integer(forKey: Keys.streamIdleMinutes)
        streamIdleMinutes = Self.streamIdleOptions.contains(savedIdle) ? savedIdle : 5
        streamCancelOnResume = defaults.bool(forKey: Keys.streamCancelOnResume)
        streamSendResumePos = defaults.bool(forKey: Keys.streamSendResumePos)
        isMacMediaMirrorEnabled = defaults.bool(forKey: Keys.macMediaMirror)
        isPhoneMediaMirrorEnabled = defaults.bool(forKey: Keys.phoneMediaMirror)
        isPhoneNowPlayingBridgeEnabled = defaults.bool(forKey: Keys.phoneNowPlayingBridge)
        isMirrorHoverFocusEnabled = defaults.object(forKey: Keys.mirrorHoverFocus) as? Bool ?? true
        isMirrorScreenOffEnabled = defaults.object(forKey: Keys.mirrorScreenOff) as? Bool ?? true
        isMirrorAlwaysOnTop = defaults.object(forKey: Keys.mirrorAlwaysOnTop) as? Bool ?? true
        isMirrorMicForwardingEnabled = defaults.bool(forKey: Keys.mirrorMicForwarding)
        isMirrorCloseAppOnExitEnabled = defaults.object(forKey: Keys.mirrorCloseAppOnExit) as? Bool ?? true
        isMirrorDockIconEnabled = defaults.bool(forKey: Keys.mirrorDockIcon)
        mirrorQualityRaw = defaults.string(forKey: Keys.mirrorQuality) ?? "auto"
        mirrorSizeRaw = defaults.string(forKey: Keys.mirrorSize) ?? "m"
        isMirrorAutoPocketEnabled = defaults.object(forKey: Keys.mirrorAutoPocket) as? Bool ?? true
        isMirrorPocketAlwaysEnabled = defaults.bool(forKey: Keys.mirrorPocketAlways)
        let storedPocketDelay = defaults.object(forKey: Keys.mirrorAutoPocketDelay) as? Int ?? 15
        mirrorAutoPocketDelay = Self.mirrorAutoPocketDelayOptions.contains(storedPocketDelay)
            ? storedPocketDelay
            : 15
        isMirrorPocketAutoHideEnabled = defaults.object(forKey: Keys.mirrorPocketAutoHide) as? Bool ?? true
        let storedPocketAutoHideDelay = defaults.object(forKey: Keys.mirrorPocketAutoHideDelay) as? Int ?? 5
        mirrorPocketAutoHideDelay = Self.mirrorPocketAutoHideDelayOptions.contains(storedPocketAutoHideDelay)
            ? storedPocketAutoHideDelay
            : 5
        let storedShotFolder = defaults.string(forKey: Keys.mirrorScreenshotFolder) ?? ""
        mirrorScreenshotFolderRaw = MirrorScreenshotFolder(rawValue: storedShotFolder)?.rawValue
            ?? MirrorScreenshotFolder.system.rawValue
        mirrorScreenshotCustomPath = defaults.string(forKey: Keys.mirrorScreenshotCustomPath)
        isMirrorScreenshotRevealEnabled = defaults.bool(forKey: Keys.mirrorScreenshotReveal)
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
        isAutoAcceptSharesEnabled = defaults.object(forKey: Keys.autoAcceptShares) as? Bool ?? true
        isAutoMountStorageEnabled = defaults.bool(forKey: Keys.autoMountStorage)
        isHeadlessSyncNotifyEnabled = defaults.bool(forKey: Keys.headlessSyncNotify)
        isFolderSyncAutoOpenEnabled = defaults.bool(forKey: Keys.folderSyncAutoOpen)
        let savedHeadlessIdle = defaults.integer(forKey: Keys.headlessIdleMinutes)
        headlessIdleMinutes = Self.headlessIdleOptions.contains(savedHeadlessIdle) ? savedHeadlessIdle : 30
        let savedHeadlessSettle = defaults.integer(forKey: Keys.headlessSettleSeconds)
        headlessSettleSeconds = Self.headlessSettleOptions.contains(savedHeadlessSettle) ? savedHeadlessSettle : 5
        isInstallSharedApksEnabled = defaults.object(forKey: Keys.installSharedApks) as? Bool ?? true
        isPreviewReceivedFilesEnabled = defaults.object(forKey: Keys.previewReceivedFiles) as? Bool ?? true
        isAutoCopySharedImageEnabled = defaults.bool(forKey: Keys.autoCopySharedImage)
        isNotifForwardEnabled = defaults.bool(forKey: Keys.notifForwardEnabled)
        isScreenGateEnabled = defaults.object(forKey: Keys.screenGateEnabled) as? Bool ?? true
        isDndSyncEnabled = defaults.object(forKey: Keys.dndSyncEnabled) as? Bool ?? true
        showSoundProfileBadge = defaults.object(forKey: Keys.showSoundProfileBadge) as? Bool ?? true
        isQuietHoursEnabled = defaults.bool(forKey: Keys.quietHoursEnabled)
        let qs = defaults.object(forKey: Keys.quietStartHour) as? Int
        let qe = defaults.object(forKey: Keys.quietEndHour) as? Int
        quietStartHour = qs ?? 22
        quietEndHour = qe ?? 7
        let storedLimit = defaults.object(forKey: Keys.topAppLimit) as? Int
        topAppLimit = min(12, max(1, storedLimit ?? 5))
        isTopAppsNotifEnabled = defaults.object(forKey: Keys.topAppsNotifEnabled) as? Bool ?? true
        isMirrorTopAppsEnabled = defaults.object(forKey: Keys.mirrorTopAppsEnabled) as? Bool ?? true
        let storedMirrorLimit = defaults.object(forKey: Keys.mirrorTopAppLimit) as? Int
        mirrorTopAppLimit = min(12, max(1, storedMirrorLimit ?? 10))
        mirrorLaunchCounts = (defaults.dictionary(forKey: Keys.mirrorLaunchCounts) as? [String: Int]) ?? [:]
        pinnedMirrorPackages = Set(defaults.stringArray(forKey: Keys.pinnedMirrorPackages) ?? [])
        isSpotlightAppsEnabled = defaults.object(forKey: Keys.spotlightAppsEnabled) as? Bool ?? true
        clipRetentionHours = initialRetention
        self.clipStore.setRetentionHours(initialRetention)
        appSounds = (defaults.dictionary(forKey: Keys.appSounds) as? [String: String]) ?? [:]
        if let histData = defaults.data(forKey: Keys.notifHistory),
           let decoded = try? JSONDecoder().decode([NotifEntry].self, from: histData) {
            notifHistory = decoded
        }

        ble.autoGattConnect = storedAutoGatt
        ble.syncClipboardImagesEnabled = isSyncClipboardImagesEnabled
        ble.setNotifForwarding(isNotifForwardEnabled)

        ble.onEndpoint = { [weak self] endpoint, rssi, name in
            self?.handleReply(endpoint, rssi: rssi, name: name)
        }
        ble.onTimeout = { [weak self] in
            self?.handleTimeout()
        }
        ble.onStateChange = { [weak self] state in
            self?.handleBluetoothStateChange(state)
        }
        ble.onPhoneClipReceived = { [weak self] envelope in
            self?.handlePhoneClipNotify(envelope)
        }
        ble.onPhoneImageAvailable = { [weak self] port, size, sha256, psm, seq, ts in
            self?.handlePhoneImageAvailable(
                port: port,
                size: size,
                sha256: sha256,
                psm: psm,
                seq: seq,
                lastCopiedAtMs: ts
            )
        }
        ble.onShareManifest = { [weak self] count in
            self?.handleShareManifest(count)
        }
        ble.onImagePushPortReady = { [weak self] port, _ in
            guard let self else { return }
            if port > 0 { self.phoneHttpPort = port }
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
            guard let self else { return }
            self.recordLocalMacText(text)
            guard text != self.lastNotifiedClip else { return }
            self.lastNotifiedClip = text
            self.notifyClipNotification(text, source: "Mac")
        }
        ble.onMacClipWhileMirrorLive = { [weak self] text in
            self?.onMirrorMacClip?(text)
        }
        ble.onClipPushed = { [weak self] text in
            self?.recordLocalMacText(text)
        }
        ble.onAutoWriteFailed = { [weak self] text, err in
            self?.handleAutoWriteFailed(text: text, error: err)
        }
        ble.prepareOutgoingClip = { [weak self] text, done in
            guard let self else { done(text); return }
            self.stampCopiedLinkIfPlaying(text) { [weak self] outgoing, linkHint in
                done(outgoing)
                if let self, let hint = linkHint, self.isGattConnected {
                    self.ble.writeNotifCommand(opcode: BleProtocol.streamOpOffer, body: [
                        "url": hint.url.absoluteString,
                        "title": String(hint.title.prefix(60)),
                        "pos": hint.posSec,
                        "mime": "text/html"
                    ])
                }
            }
        }
        ble.onGattStatusChange = { [weak self] connected in
            guard let self else { return }
            if connected, let btName = self.ble.activePeripheralName {
                self.deviceName = btName
                self.setup.updateFriendlyName(btName, forIP: self.endpoint?.ip)
            }
            self.handleGattStatus(connected)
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
        ble.onPhoneBatteryNotification = { [weak self] pct, charging in
            guard let self, self.isNotifForwardEnabled, !charging else { return }
            PhoneNotificationBanners.shared.showLowBatteryNotification(pct: pct)
            self.appendLog("Android battery low: \(pct)%")
        }
        ble.onTelemetryReceived = { [weak self] telemetry in
            self?.applyTelemetry(telemetry)
        }
        ble.onAdbState = { [weak self] state, wifiIp in
            self?.handleAdbState(state, wifiIp: wifiIp)
        }

        PhoneNotificationBanners.shared.onReplyAction = { [weak self] nk, text in
            self?.replyToNotif(notifKey: nk, text: text)
        }
        PhoneNotificationBanners.shared.onMarkReadAction = { [weak self] nk in
            self?.markNotifRead(notifKey: nk)
        }
        PhoneNotificationBanners.shared.onDismissAction = { [weak self] nk in
            self?.dismissNotif(notifKey: nk)
        }
        PhoneNotificationBanners.shared.onOpenAction = { [weak self] nk, pkg in
            self?.openNotifApp(notifKey: nk, pkg: pkg)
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
        updateMediaRemoteHelper()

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
            self?.macSharePathMonitor.cancel()
            self?.unmountStorage(synchronous: true)
            self?.shutdownAdbForQuit()
        }

        observeSystemWake()
        observeMacSharePath()
        self.clipStore.prune()
        publishClipboardState()
        ble.setPasteboardNotificationEnabled(isClipboardNotifyEnabled)
        applySmartSyncState()
        // Throwaway snapshot models must not steal the live app's socket.
        if startsControlServer {
            applyControlServerState()
        }

    }

    // MARK: - Derived UI state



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
            let chosen = ble.activePeripheralName ?? name
            self.deviceName = chosen
            if chosen.caseInsensitiveCompare("Android") != .orderedSame {
                self.setup.updateFriendlyName(chosen, forIP: self.endpoint?.ip)
            }
        }
        if switchingDeviceIdentity != nil {
            finishDeviceSwitch(matched: true)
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


    func stopProbing() {
        isProbing = false
        probeStarted = nil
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
