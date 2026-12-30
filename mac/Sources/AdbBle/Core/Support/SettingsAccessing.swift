import Foundation

/// Shared settings accessors for feature stores. Writes route through
/// AppModelSettingsStore so persistence and change handling stay in one place.
protocol SettingsAccessing: AnyObject {
    var settings: AppModelSettingsStore { get }
}

extension SettingsAccessing {
    var isNotificationsPresented: Bool {
        get { settings.isNotificationsPresented }
        set { settings.isNotificationsPresented = newValue }
    }
    var endpoint: Endpoint? {
        get { settings.endpoint }
        set { settings.endpoint = newValue }
    }
    var streamOfferTTLMinutes: Int {
        get { settings.streamOfferTTLMinutes }
        set { settings.streamOfferTTLMinutes = newValue }
    }
    var streamIdleMinutes: Int {
        get { settings.streamIdleMinutes }
        set { settings.streamIdleMinutes = newValue }
    }
    var streamCancelOnResume: Bool {
        get { settings.streamCancelOnResume }
        set { settings.streamCancelOnResume = newValue }
    }
    var streamSendResumePos: Bool {
        get { settings.streamSendResumePos }
        set { settings.streamSendResumePos = newValue }
    }
    var isAutoVideoHandoverEnabled: Bool {
        get { settings.isAutoVideoHandoverEnabled }
        set { settings.isAutoVideoHandoverEnabled = newValue }
    }
    var isMirrorHoverFocusEnabled: Bool {
        get { settings.isMirrorHoverFocusEnabled }
        set { settings.isMirrorHoverFocusEnabled = newValue }
    }
    var isMirrorScreenOffEnabled: Bool {
        get { settings.isMirrorScreenOffEnabled }
        set { settings.isMirrorScreenOffEnabled = newValue }
    }
    var isMirrorAlwaysOnTop: Bool {
        get { settings.isMirrorAlwaysOnTop }
        set { settings.isMirrorAlwaysOnTop = newValue }
    }
    var isMirrorMicForwardingEnabled: Bool {
        get { settings.isMirrorMicForwardingEnabled }
        set { settings.isMirrorMicForwardingEnabled = newValue }
    }
    var isMirrorCloseAppOnExitEnabled: Bool {
        get { settings.isMirrorCloseAppOnExitEnabled }
        set { settings.isMirrorCloseAppOnExitEnabled = newValue }
    }
    var isMirrorDockIconEnabled: Bool {
        get { settings.isMirrorDockIconEnabled }
        set { settings.isMirrorDockIconEnabled = newValue }
    }
    var mirrorQualityRaw: String {
        get { settings.mirrorQualityRaw }
        set { settings.mirrorQualityRaw = newValue }
    }
    var mirrorSizeRaw: String {
        get { settings.mirrorSizeRaw }
        set { settings.mirrorSizeRaw = newValue }
    }
    var useLiveActivitiesForPills: Bool {
        get { settings.useLiveActivitiesForPills }
        set { settings.useLiveActivitiesForPills = newValue }
    }
    var isMirrorAutoPocketEnabled: Bool {
        get { settings.isMirrorAutoPocketEnabled }
        set { settings.isMirrorAutoPocketEnabled = newValue }
    }
    var isMirrorPocketAlwaysEnabled: Bool {
        get { settings.isMirrorPocketAlwaysEnabled }
        set { settings.isMirrorPocketAlwaysEnabled = newValue }
    }
    var mirrorAutoPocketDelay: Int {
        get { settings.mirrorAutoPocketDelay }
        set { settings.mirrorAutoPocketDelay = newValue }
    }
    var isMirrorPocketAutoHideEnabled: Bool {
        get { settings.isMirrorPocketAutoHideEnabled }
        set { settings.isMirrorPocketAutoHideEnabled = newValue }
    }
    var mirrorPocketAutoHideDelay: Int {
        get { settings.mirrorPocketAutoHideDelay }
        set { settings.mirrorPocketAutoHideDelay = newValue }
    }
    var mirrorScreenshotFolderRaw: String {
        get { settings.mirrorScreenshotFolderRaw }
        set { settings.mirrorScreenshotFolderRaw = newValue }
    }
    var mirrorScreenshotCustomPath: String? {
        get { settings.mirrorScreenshotCustomPath }
        set { settings.mirrorScreenshotCustomPath = newValue }
    }
    var isMirrorScreenshotRevealEnabled: Bool {
        get { settings.isMirrorScreenshotRevealEnabled }
        set { settings.isMirrorScreenshotRevealEnabled = newValue }
    }
    var isMacMediaMirrorEnabled: Bool {
        get { settings.isMacMediaMirrorEnabled }
        set { settings.isMacMediaMirrorEnabled = newValue }
    }
    var isPhoneMediaMirrorEnabled: Bool {
        get { settings.isPhoneMediaMirrorEnabled }
        set { settings.isPhoneMediaMirrorEnabled = newValue }
    }
    var isPhoneNowPlayingBridgeEnabled: Bool {
        get { settings.isPhoneNowPlayingBridgeEnabled }
        set { settings.isPhoneNowPlayingBridgeEnabled = newValue }
    }
    var isAutoAcceptSharesEnabled: Bool {
        get { settings.isAutoAcceptSharesEnabled }
        set { settings.isAutoAcceptSharesEnabled = newValue }
    }
    var isHeadlessSyncNotifyEnabled: Bool {
        get { settings.isHeadlessSyncNotifyEnabled }
        set { settings.isHeadlessSyncNotifyEnabled = newValue }
    }
    var isFolderSyncAutoOpenEnabled: Bool {
        get { settings.isFolderSyncAutoOpenEnabled }
        set { settings.isFolderSyncAutoOpenEnabled = newValue }
    }
    var headlessIdleMinutes: Int {
        get { settings.headlessIdleMinutes }
        set { settings.headlessIdleMinutes = newValue }
    }
    var headlessSettleSeconds: Int {
        get { settings.headlessSettleSeconds }
        set { settings.headlessSettleSeconds = newValue }
    }
    var isAutoMountStorageEnabled: Bool {
        get { settings.isAutoMountStorageEnabled }
        set { settings.isAutoMountStorageEnabled = newValue }
    }
    var isInstallSharedApksEnabled: Bool {
        get { settings.isInstallSharedApksEnabled }
        set { settings.isInstallSharedApksEnabled = newValue }
    }
    var isPreviewReceivedFilesEnabled: Bool {
        get { settings.isPreviewReceivedFilesEnabled }
        set { settings.isPreviewReceivedFilesEnabled = newValue }
    }
    var isAutoCopySharedImageEnabled: Bool {
        get { settings.isAutoCopySharedImageEnabled }
        set { settings.isAutoCopySharedImageEnabled = newValue }
    }
    var isSmartAutoSync: Bool {
        get { settings.isSmartAutoSync }
        set { settings.isSmartAutoSync = newValue }
    }
    var isClipboardNotifyEnabled: Bool {
        get { settings.isClipboardNotifyEnabled }
        set { settings.isClipboardNotifyEnabled = newValue }
    }
    var isLinkNotifyEnabled: Bool {
        get { settings.isLinkNotifyEnabled }
        set { settings.isLinkNotifyEnabled = newValue }
    }
    var isLinkPreviewsEnabled: Bool {
        get { settings.isLinkPreviewsEnabled }
        set { settings.isLinkPreviewsEnabled = newValue }
    }
    var isSyncClipboardImagesEnabled: Bool {
        get { settings.isSyncClipboardImagesEnabled }
        set { settings.isSyncClipboardImagesEnabled = newValue }
    }
    var isClipScreenGateEnabled: Bool {
        get { settings.isClipScreenGateEnabled }
        set { settings.isClipScreenGateEnabled = newValue }
    }
    var isAutoSyncScreenshotsEnabled: Bool {
        get { settings.isAutoSyncScreenshotsEnabled }
        set { settings.isAutoSyncScreenshotsEnabled = newValue }
    }
    var isNotifForwardEnabled: Bool {
        get { settings.isNotifForwardEnabled }
        set { settings.isNotifForwardEnabled = newValue }
    }
    var isScreenGateEnabled: Bool {
        get { settings.isScreenGateEnabled }
        set { settings.isScreenGateEnabled = newValue }
    }
    var isDndSyncEnabled: Bool {
        get { settings.isDndSyncEnabled }
        set { settings.isDndSyncEnabled = newValue }
    }
    var showSoundProfileBadge: Bool {
        get { settings.showSoundProfileBadge }
        set { settings.showSoundProfileBadge = newValue }
    }
    var isQuietHoursEnabled: Bool {
        get { settings.isQuietHoursEnabled }
        set { settings.isQuietHoursEnabled = newValue }
    }
    var quietStartHour: Int {
        get { settings.quietStartHour }
        set { settings.quietStartHour = newValue }
    }
    var quietEndHour: Int {
        get { settings.quietEndHour }
        set { settings.quietEndHour = newValue }
    }
    var isMirrorTopAppsEnabled: Bool {
        get { settings.isMirrorTopAppsEnabled }
        set { settings.isMirrorTopAppsEnabled = newValue }
    }
    var isSpotlightAppsEnabled: Bool {
        get { settings.isSpotlightAppsEnabled }
        set { settings.isSpotlightAppsEnabled = newValue }
    }
    var phoneHttpPort: Int {
        get { settings.phoneHttpPort }
        set { settings.phoneHttpPort = newValue }
    }
    var autoConnect: Bool {
        get { settings.autoConnect }
        set { settings.autoConnect = newValue }
    }
    var aiAgentControlEnabled: Bool {
        get { settings.aiAgentControlEnabled }
        set { settings.aiAgentControlEnabled = newValue }
    }
    var macShareEnabled: Bool {
        get { settings.macShareEnabled }
        set { settings.macShareEnabled = newValue }
    }
    var macShareReadOnly: Bool {
        get { settings.macShareReadOnly }
        set { settings.macShareReadOnly = newValue }
    }
    var macShareRequireUnlocked: Bool {
        get { settings.macShareRequireUnlocked }
        set { settings.macShareRequireUnlocked = newValue }
    }
    var macShareScopeRaw: String {
        get { settings.macShareScopeRaw }
        set { settings.macShareScopeRaw = newValue }
    }
    var macShareCustomPath: String? {
        get { settings.macShareCustomPath }
        set { settings.macShareCustomPath = newValue }
    }
    var autoUpdatePhoneApp: Bool {
        get { settings.autoUpdatePhoneApp }
        set { settings.autoUpdatePhoneApp = newValue }
    }
    var autoGattConnect: Bool {
        get { settings.autoGattConnect }
        set { settings.autoGattConnect = newValue }
    }
    var isBleHighTxPowerEnabled: Bool {
        get { settings.isBleHighTxPowerEnabled }
        set { settings.isBleHighTxPowerEnabled = newValue }
    }
    var timeout: Double {
        get { settings.timeout }
        set { settings.timeout = newValue }
    }

    var isInQuietHours: Bool { settings.isInQuietHours }
}
