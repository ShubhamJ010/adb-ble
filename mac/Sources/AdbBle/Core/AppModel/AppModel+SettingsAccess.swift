import Foundation

extension AppModel {
    /// Notifications panel expanded from the device notification pill.
    var isNotificationsPresented: Bool {
        get { settings.isNotificationsPresented }
        set {
            settings.isNotificationsPresented = newValue
            isNotificationsPresentedDidChange()
        }
    }

    var endpoint: Endpoint? {
        get { settings.endpoint }
        set {
            let oldValue = settings.endpoint
            settings.endpoint = newValue
            endpointDidChange(oldValue: oldValue)
        }
    }

    /// Minutes before an untapped stream offer auto-closes.
    var streamOfferTTLMinutes: Int {
        get { settings.streamOfferTTLMinutes }
        set {
            settings.streamOfferTTLMinutes = newValue
            streamOfferTTLMinutesDidChange()
        }
    }

    /// Minutes after the last GET before an active stream server stops.
    var streamIdleMinutes: Int {
        get { settings.streamIdleMinutes }
        set {
            settings.streamIdleMinutes = newValue
            streamIdleMinutesDidChange()
        }
    }

    /// Clear an untapped auto offer if Mac resumes playback.
    var streamCancelOnResume: Bool {
        get { settings.streamCancelOnResume }
        set {
            settings.streamCancelOnResume = newValue
            streamCancelOnResumeDidChange()
        }
    }

    /// Include current playback timestamp for local streams and copied browser links.
    var streamSendResumePos: Bool {
        get { settings.streamSendResumePos }
        set {
            settings.streamSendResumePos = newValue
            streamSendResumePosDidChange()
        }
    }

    var isAutoVideoHandoverEnabled: Bool {
        get { settings.isAutoVideoHandoverEnabled }
        set {
            settings.isAutoVideoHandoverEnabled = newValue
            isAutoVideoHandoverEnabledDidChange()
        }
    }

    /// Mirror window focus mode: true = focus/wake on hover, false = click to focus.
    var isMirrorHoverFocusEnabled: Bool {
        get { settings.isMirrorHoverFocusEnabled }
        set {
            settings.isMirrorHoverFocusEnabled = newValue
            isMirrorHoverFocusEnabledDidChange()
        }
    }

    /// Keep physical phone display dark (`SET_DISPLAY_POWER(0)`) while mirroring.
    var isMirrorScreenOffEnabled: Bool {
        get { settings.isMirrorScreenOffEnabled }
        set {
            settings.isMirrorScreenOffEnabled = newValue
            isMirrorScreenOffEnabledDidChange()
        }
    }

    /// Keep mirror window above normal windows (`.floating` vs `.normal`).
    var isMirrorAlwaysOnTop: Bool {
        get { settings.isMirrorAlwaysOnTop }
        set {
            settings.isMirrorAlwaysOnTop = newValue
            isMirrorAlwaysOnTopDidChange()
        }
    }

    /// Send the Mac microphone to the phone's microphone input while mirroring.
    /// Applies when a mirror session starts.
    var isMirrorMicForwardingEnabled: Bool {
        get { settings.isMirrorMicForwardingEnabled }
        set {
            settings.isMirrorMicForwardingEnabled = newValue
            isMirrorMicForwardingEnabledDidChange()
        }
    }

    /// Single-app mirror: close the app when the mirror closes instead of
    /// moving its task back to the phone's main display. Default on.
    var isMirrorCloseAppOnExitEnabled: Bool {
        get { settings.isMirrorCloseAppOnExitEnabled }
        set {
            settings.isMirrorCloseAppOnExitEnabled = newValue
            isMirrorCloseAppOnExitEnabledDidChange()
        }
    }

    /// Single-app mirror: show the mirrored app's icon in the Dock. Default
    /// off — with it off the app stays menu-bar only during any mirror.
    var isMirrorDockIconEnabled: Bool {
        get { settings.isMirrorDockIconEnabled }
        set {
            settings.isMirrorDockIconEnabled = newValue
            isMirrorDockIconEnabledDidChange()
        }
    }

    /// Stream quality mode: `"auto"`, `"high"`, or `"saver"`.
    var mirrorQualityRaw: String {
        get { settings.mirrorQualityRaw }
        set {
            settings.mirrorQualityRaw = newValue
            mirrorQualityRawDidChange()
        }
    }

    /// Window height preset: `"s"` (440), `"m"` (540), or `"l"` (660).
    var mirrorSizeRaw: String {
        get { settings.mirrorSizeRaw }
        set {
            settings.mirrorSizeRaw = newValue
            mirrorSizeRawDidChange()
        }
    }

    /// On macOS 27.3+, prefer Live Activities for calls & transfers instead of
    /// the built-in widgets popover (`⌃⌘W`). Pre-27.3 always uses widgets.
    var useLiveActivitiesForPills: Bool {
        get { settings.useLiveActivitiesForPills }
        set {
            settings.useLiveActivitiesForPills = newValue
            useLiveActivitiesForPillsDidChange()
        }
    }

    var isMirrorAutoPocketEnabled: Bool {
        get { settings.isMirrorAutoPocketEnabled }
        set {
            settings.isMirrorAutoPocketEnabled = newValue
            isMirrorAutoPocketEnabledDidChange()
        }
    }

    /// Open the mirror pocketed at launch; the Mirror button removes it.
    var isMirrorPocketAlwaysEnabled: Bool {
        get { settings.isMirrorPocketAlwaysEnabled }
        set {
            settings.isMirrorPocketAlwaysEnabled = newValue
            isMirrorPocketAlwaysEnabledDidChange()
        }
    }

    /// Seconds asleep before auto pocket starts. Default 15.
    var mirrorAutoPocketDelay: Int {
        get { settings.mirrorAutoPocketDelay }
        set {
            settings.mirrorAutoPocketDelay = newValue
            mirrorAutoPocketDelayDidChange()
        }
    }

    /// Auto-hide the pocket wedge after idle time; moving the mouse near that screen edge reveals it.
    var isMirrorPocketAutoHideEnabled: Bool {
        get { settings.isMirrorPocketAutoHideEnabled }
        set {
            settings.isMirrorPocketAutoHideEnabled = newValue
            isMirrorPocketAutoHideEnabledDidChange()
        }
    }

    /// Seconds idle before the pocket wedge auto-hides. Default 5.
    var mirrorPocketAutoHideDelay: Int {
        get { settings.mirrorPocketAutoHideDelay }
        set {
            settings.mirrorPocketAutoHideDelay = newValue
            mirrorPocketAutoHideDelayDidChange()
        }
    }

    /// Save location for `⌃⌘S` mirror screenshots.
    var mirrorScreenshotFolderRaw: String {
        get { settings.mirrorScreenshotFolderRaw }
        set {
            settings.mirrorScreenshotFolderRaw = newValue
            mirrorScreenshotFolderRawDidChange()
        }
    }

    var mirrorScreenshotCustomPath: String? {
        get { settings.mirrorScreenshotCustomPath }
        set {
            settings.mirrorScreenshotCustomPath = newValue
            mirrorScreenshotCustomPathDidChange()
        }
    }

    /// Reveal a saved screenshot in Finder after capture.
    var isMirrorScreenshotRevealEnabled: Bool {
        get { settings.isMirrorScreenshotRevealEnabled }
        set {
            settings.isMirrorScreenshotRevealEnabled = newValue
            isMirrorScreenshotRevealEnabledDidChange()
        }
    }

    var isMacMediaMirrorEnabled: Bool {
        get { settings.isMacMediaMirrorEnabled }
        set {
            settings.isMacMediaMirrorEnabled = newValue
            isMacMediaMirrorEnabledDidChange()
        }
    }

    /// Mirror Android playback into the Mac app panel. On by default.
    var isPhoneMediaMirrorEnabled: Bool {
        get { settings.isPhoneMediaMirrorEnabled }
        set {
            settings.isPhoneMediaMirrorEnabled = newValue
            isPhoneMediaMirrorEnabledDidChange()
        }
    }

    /// Expose Android playback to macOS Control Center / media keys. On by default.
    var isPhoneNowPlayingBridgeEnabled: Bool {
        get { settings.isPhoneNowPlayingBridgeEnabled }
        set {
            settings.isPhoneNowPlayingBridgeEnabled = newValue
            isPhoneNowPlayingBridgeEnabledDidChange()
        }
    }

    /// Automatically download files shared while the phone link is up, instead
    /// of asking Accept/Reject in the pill first.
    var isAutoAcceptSharesEnabled: Bool {
        get { settings.isAutoAcceptSharesEnabled }
        set {
            settings.isAutoAcceptSharesEnabled = newValue
            isAutoAcceptSharesEnabledDidChange()
        }
    }

    /// Show macOS notifications for headless WebDAV/rclone sync events.
    var isHeadlessSyncNotifyEnabled: Bool {
        get { settings.isHeadlessSyncNotifyEnabled }
        set {
            settings.isHeadlessSyncNotifyEnabled = newValue
            isHeadlessSyncNotifyEnabledDidChange()
        }
    }

    /// Automatically open the menu bar widgets popup when a folder sync starts.
    var isFolderSyncAutoOpenEnabled: Bool {
        get { settings.isFolderSyncAutoOpenEnabled }
        set {
            settings.isFolderSyncAutoOpenEnabled = newValue
            isFolderSyncAutoOpenEnabledDidChange()
        }
    }

    /// Minutes of inactivity before a headless WebDAV server stops itself.
    var headlessIdleMinutes: Int {
        get { settings.headlessIdleMinutes }
        set {
            settings.headlessIdleMinutes = newValue
            headlessIdleMinutesDidChange()
        }
    }

    /// Seconds of quiet after the last transfer before a headless sync finishes.
    var headlessSettleSeconds: Int {
        get { settings.headlessSettleSeconds }
        set {
            settings.headlessSettleSeconds = newValue
            headlessSettleSecondsDidChange()
        }
    }

    var isAutoMountStorageEnabled: Bool {
        get { settings.isAutoMountStorageEnabled }
        set {
            settings.isAutoMountStorageEnabled = newValue
            isAutoMountStorageEnabledDidChange()
        }
    }

    /// Offer a one-tap install after sending an `.apk` to the phone.
    var isInstallSharedApksEnabled: Bool {
        get { settings.isInstallSharedApksEnabled }
        set {
            settings.isInstallSharedApksEnabled = newValue
            isInstallSharedApksEnabledDidChange()
        }
    }

    /// Open a shared image or PDF in Quick Look when it lands.
    var isPreviewReceivedFilesEnabled: Bool {
        get { settings.isPreviewReceivedFilesEnabled }
        set {
            settings.isPreviewReceivedFilesEnabled = newValue
            isPreviewReceivedFilesEnabledDidChange()
        }
    }

    /// Copy a single shared image (<= 12 MB) from Android to clipboard instead of Downloads.
    var isAutoCopySharedImageEnabled: Bool {
        get { settings.isAutoCopySharedImageEnabled }
        set {
            settings.isAutoCopySharedImageEnabled = newValue
            isAutoCopySharedImageEnabledDidChange()
        }
    }

    /// Smart Auto Sync — seamless two-way clipboard mirroring between Mac and Android
    /// with intelligent standby and automatic handover on sleep and wake.
    /// Off by default: Pull / Push stay manual.
    var isSmartAutoSync: Bool {
        get { settings.isSmartAutoSync }
        set {
            settings.isSmartAutoSync = newValue
            isSmartAutoSyncDidChange()
        }
    }

    /// “Notify Clipboard Changes” — a Mac notification every time the clipboard
    /// changes on either side.
    var isClipboardNotifyEnabled: Bool {
        get { settings.isClipboardNotifyEnabled }
        set {
            settings.isClipboardNotifyEnabled = newValue
            isClipboardNotifyEnabledDidChange()
        }
    }

    /// “Notify Shared Links” — a rich Mac notification with domain and Open Link action
    /// whenever a link is shared. Defaults to ON.
    var isLinkNotifyEnabled: Bool {
        get { settings.isLinkNotifyEnabled }
        set {
            settings.isLinkNotifyEnabled = newValue
            isLinkNotifyEnabledDidChange()
        }
    }

    /// “Rich Link Previews” — fetches Open Graph title, description, favicon, and
    /// preview image on the Mac for copied links. Defaults to ON.
    var isLinkPreviewsEnabled: Bool {
        get { settings.isLinkPreviewsEnabled }
        set {
            settings.isLinkPreviewsEnabled = newValue
            isLinkPreviewsEnabledDidChange()
        }
    }

    var isSyncClipboardImagesEnabled: Bool {
        get { settings.isSyncClipboardImagesEnabled }
        set {
            settings.isSyncClipboardImagesEnabled = newValue
            isSyncClipboardImagesEnabledDidChange()
        }
    }

    /// “Copy Only When Screen On” — clips from this Mac are written to the Android
    /// clipboard only while its screen is on. Off by default, so a normal sync
    /// never holds a clip back.
    var isClipScreenGateEnabled: Bool {
        get { settings.isClipScreenGateEnabled }
        set {
            settings.isClipScreenGateEnabled = newValue
            isClipScreenGateEnabledDidChange()
        }
    }

    /// True while Mac→Android clipboard must stay local (gate on, screen off).
    var isAutoSyncScreenshotsEnabled: Bool {
        get { settings.isAutoSyncScreenshotsEnabled }
        set {
            settings.isAutoSyncScreenshotsEnabled = newValue
            isAutoSyncScreenshotsEnabledDidChange()
        }
    }

    /// The link policy is needed by two-way sync, clip notifications, notif forwarding, and auto GATT connect.
    var isNotifForwardEnabled: Bool {
        get { settings.isNotifForwardEnabled }
        set {
            settings.isNotifForwardEnabled = newValue
            isNotifForwardEnabledDidChange()
        }
    }

    var isScreenGateEnabled: Bool {
        get { settings.isScreenGateEnabled }
        set {
            settings.isScreenGateEnabled = newValue
            isScreenGateEnabledDidChange()
        }
    }

    var isDndSyncEnabled: Bool {
        get { settings.isDndSyncEnabled }
        set {
            settings.isDndSyncEnabled = newValue
            isDndSyncEnabledDidChange()
        }
    }

    var showSoundProfileBadge: Bool {
        get { settings.showSoundProfileBadge }
        set {
            settings.showSoundProfileBadge = newValue
            showSoundProfileBadgeDidChange()
        }
    }

    var isQuietHoursEnabled: Bool {
        get { settings.isQuietHoursEnabled }
        set {
            settings.isQuietHoursEnabled = newValue
            isQuietHoursEnabledDidChange()
        }
    }

    var quietStartHour: Int {
        get { settings.quietStartHour }
        set {
            settings.quietStartHour = newValue
            quietStartHourDidChange()
        }
    }

    var quietEndHour: Int {
        get { settings.quietEndHour }
        set {
            settings.quietEndHour = newValue
            quietEndHourDidChange()
        }
    }

    var isMirrorTopAppsEnabled: Bool {
        get { settings.isMirrorTopAppsEnabled }
        set {
            settings.isMirrorTopAppsEnabled = newValue
            isMirrorTopAppsEnabledDidChange()
        }
    }

    var isSpotlightAppsEnabled: Bool {
        get { settings.isSpotlightAppsEnabled }
        set {
            settings.isSpotlightAppsEnabled = newValue
            isSpotlightAppsEnabledDidChange()
        }
    }

    var phoneHttpPort: Int {
        get { settings.phoneHttpPort }
        set {
            let oldValue = settings.phoneHttpPort
            settings.phoneHttpPort = newValue
            phoneHttpPortDidChange(oldValue: oldValue)
        }
    }

    /// Run `adb connect` automatically when the Android replies.
    var autoConnect: Bool {
        get { settings.autoConnect }
        set {
            settings.autoConnect = newValue
            autoConnectDidChange()
        }
    }

    /// Local Unix socket (`control.sock`, mode 0600) for AI agents & CLI; enabled by default.
    var aiAgentControlEnabled: Bool {
        get { settings.aiAgentControlEnabled }
        set {
            settings.aiAgentControlEnabled = newValue
            aiAgentControlEnabledDidChange()
        }
    }

    var macShareEnabled: Bool {
        get { settings.macShareEnabled }
        set {
            settings.macShareEnabled = newValue
            macShareEnabledDidChange()
        }
    }

    var macShareReadOnly: Bool {
        get { settings.macShareReadOnly }
        set {
            settings.macShareReadOnly = newValue
            macShareReadOnlyDidChange()
        }
    }

    var macShareRequireUnlocked: Bool {
        get { settings.macShareRequireUnlocked }
        set {
            settings.macShareRequireUnlocked = newValue
            macShareRequireUnlockedDidChange()
        }
    }

    var macShareScopeRaw: String {
        get { settings.macShareScopeRaw }
        set {
            settings.macShareScopeRaw = newValue
            macShareScopeRawDidChange()
        }
    }

    var macShareCustomPath: String? {
        get { settings.macShareCustomPath }
        set {
            settings.macShareCustomPath = newValue
            macShareCustomPathDidChange()
        }
    }

    /// Update the Android app when telemetry shows a newer version ships
    /// in this Mac build. The install runs over a short, temporary ADB session.
    var autoUpdatePhoneApp: Bool {
        get { settings.autoUpdatePhoneApp }
        set {
            settings.autoUpdatePhoneApp = newValue
            autoUpdatePhoneAppDidChange()
        }
    }

    /// Automatically connect to Android GATT server (CB00) when discovered.
    var autoGattConnect: Bool {
        get { settings.autoGattConnect }
        set {
            settings.autoGattConnect = newValue
            autoGattConnectDidChange()
        }
    }

    /// Use the phone's high passive BLE TX power for better range through walls.
    var isBleHighTxPowerEnabled: Bool {
        get { settings.isBleHighTxPowerEnabled }
        set {
            settings.isBleHighTxPowerEnabled = newValue
            isBleHighTxPowerEnabledDidChange()
        }
    }

    /// Seconds to wait for the Android's beacon.
    var timeout: Double {
        get { settings.timeout }
        set {
            settings.timeout = newValue
            timeoutDidChange()
        }
    }

}
