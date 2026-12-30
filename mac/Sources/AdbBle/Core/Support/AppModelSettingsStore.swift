import Foundation
import Observation

@Observable
final class AppModelSettingsStore {
    struct Dependencies {
        let updateCachedAdbEndpoint: (Endpoint) -> Void
        let streamApplyMediaWatcherState: () -> Void
        let log: (String) -> Void
        let isMirrorDisplayActive: () -> Bool
        let mirrorDisplayPower: (Bool, TimeInterval) -> Void
        let mediaApplyMacMediaMirrorState: () -> Void
        let mediaPhoneMirrorEnabledChanged: (Bool) -> Void
        let mediaNowPlayingBridgeEnabledChanged: (Bool, Bool) -> Void
        let bleSetPasteboardNotificationEnabled: (Bool) -> Void
        let bleSetSyncClipboardImagesEnabled: (Bool) -> Void
        let bleWriteClipboardImageSyncEnabled: (Bool) -> Void
        let bleWriteScreenshotSyncEnabled: (Bool) -> Void
        let bleSetAutoGattConnect: (Bool) -> Void
        let bleDisconnectGatt: () -> Void
        let bleWriteNotifCommand: (UInt8, [String: Any]) -> Void
        let linkApplySmartSyncState: () -> Void
        let linkConnectGatt: () -> Void
        let linkWantsLiveLink: () -> Bool
        let linkIsGattConnected: () -> Bool
        let bumpLinkPreviewEpoch: () -> Void
        let notificationsSyncPhoneNotifSettings: () -> Void
        let notificationsClearMenuBarNotifications: () -> Void
        let flushQuietQueueIfNeeded: (Bool) -> Void
        let spotlightSyncEnabledChanged: (Bool) -> Void
        let applyControlServerState: () -> Void
        let macShareSync: () -> Void
        let macShareSetReadOnly: (Bool) -> Void
        let macShareRefreshGate: () -> Void
        let macShareRestartIfServing: () -> Void
        let maybeAutoUpdatePhoneApp: () -> Void
        let syncInstalledApps: () -> Void
        let phoneInstalledAppsEmpty: () -> Bool
    }

    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var isNotificationsPresented: Bool = false {
        didSet { isNotificationsPresentedDidChange() }
    }
    var endpoint: Endpoint? {
        didSet { endpointDidChange(oldValue: oldValue) }
    }
    var streamOfferTTLMinutes: Int = 2 {
        didSet { streamOfferTTLMinutesDidChange() }
    }
    var streamIdleMinutes: Int = 5 {
        didSet { streamIdleMinutesDidChange() }
    }
    var streamCancelOnResume: Bool = true {
        didSet { streamCancelOnResumeDidChange() }
    }
    var streamSendResumePos: Bool = true {
        didSet { streamSendResumePosDidChange() }
    }
    var streamHoldSleep: Bool = false {
        didSet { streamHoldSleepDidChange() }
    }
    var isAutoVideoHandoverEnabled: Bool {
        didSet { isAutoVideoHandoverEnabledDidChange() }
    }
    var isMirrorHoverFocusEnabled: Bool {
        didSet { isMirrorHoverFocusEnabledDidChange() }
    }
    var isMirrorScreenOffEnabled: Bool {
        didSet { isMirrorScreenOffEnabledDidChange() }
    }
    var isMirrorAlwaysOnTop: Bool {
        didSet { isMirrorAlwaysOnTopDidChange() }
    }
    var isMirrorMicForwardingEnabled: Bool {
        didSet { isMirrorMicForwardingEnabledDidChange() }
    }
    var isMirrorCloseAppOnExitEnabled: Bool {
        didSet { isMirrorCloseAppOnExitEnabledDidChange() }
    }
    var isMirrorDockIconEnabled: Bool {
        didSet { isMirrorDockIconEnabledDidChange() }
    }
    var mirrorQualityRaw: String {
        didSet { mirrorQualityRawDidChange() }
    }
    var mirrorSizeRaw: String {
        didSet { mirrorSizeRawDidChange() }
    }
    var useLiveActivitiesForPills: Bool {
        didSet { useLiveActivitiesForPillsDidChange() }
    }
    var isMirrorAutoPocketEnabled: Bool {
        didSet { isMirrorAutoPocketEnabledDidChange() }
    }
    var isMirrorPocketAlwaysEnabled: Bool {
        didSet { isMirrorPocketAlwaysEnabledDidChange() }
    }
    var mirrorAutoPocketDelay: Int {
        didSet { mirrorAutoPocketDelayDidChange() }
    }
    var isMirrorPocketAutoHideEnabled: Bool {
        didSet { isMirrorPocketAutoHideEnabledDidChange() }
    }
    var mirrorPocketAutoHideDelay: Int {
        didSet { mirrorPocketAutoHideDelayDidChange() }
    }
    var mirrorScreenshotFolderRaw: String {
        didSet { mirrorScreenshotFolderRawDidChange() }
    }
    var mirrorScreenshotCustomPath: String? {
        didSet { mirrorScreenshotCustomPathDidChange() }
    }
    var isMirrorScreenshotRevealEnabled: Bool {
        didSet { isMirrorScreenshotRevealEnabledDidChange() }
    }
    var isMacMediaMirrorEnabled: Bool {
        didSet { isMacMediaMirrorEnabledDidChange() }
    }
    var isPhoneMediaMirrorEnabled: Bool = true {
        didSet { isPhoneMediaMirrorEnabledDidChange() }
    }
    var isPhoneNowPlayingBridgeEnabled: Bool = true {
        didSet { isPhoneNowPlayingBridgeEnabledDidChange() }
    }
    var isAutoAcceptSharesEnabled: Bool {
        didSet { isAutoAcceptSharesEnabledDidChange() }
    }
    var isHeadlessSyncNotifyEnabled: Bool = true {
        didSet { isHeadlessSyncNotifyEnabledDidChange() }
    }
    var isFolderSyncAutoOpenEnabled: Bool = false {
        didSet { isFolderSyncAutoOpenEnabledDidChange() }
    }
    var headlessIdleMinutes: Int = 30 {
        didSet { headlessIdleMinutesDidChange() }
    }
    var headlessSettleSeconds: Int = 5 {
        didSet { headlessSettleSecondsDidChange() }
    }
    var isAutoMountStorageEnabled: Bool {
        didSet { isAutoMountStorageEnabledDidChange() }
    }
    var isInstallSharedApksEnabled: Bool {
        didSet { isInstallSharedApksEnabledDidChange() }
    }
    var isPreviewReceivedFilesEnabled: Bool {
        didSet { isPreviewReceivedFilesEnabledDidChange() }
    }
    var isAutoCopySharedImageEnabled: Bool {
        didSet { isAutoCopySharedImageEnabledDidChange() }
    }
    var isSmartAutoSync: Bool {
        didSet { isSmartAutoSyncDidChange() }
    }
    var isClipboardNotifyEnabled: Bool {
        didSet { isClipboardNotifyEnabledDidChange() }
    }
    var isLinkNotifyEnabled: Bool {
        didSet { isLinkNotifyEnabledDidChange() }
    }
    var isLinkPreviewsEnabled: Bool {
        didSet { isLinkPreviewsEnabledDidChange() }
    }
    var isSyncClipboardImagesEnabled: Bool {
        didSet { isSyncClipboardImagesEnabledDidChange() }
    }
    var isClipScreenGateEnabled: Bool {
        didSet { isClipScreenGateEnabledDidChange() }
    }
    var isAutoSyncScreenshotsEnabled: Bool {
        didSet { isAutoSyncScreenshotsEnabledDidChange() }
    }
    var isNotifForwardEnabled: Bool {
        didSet { isNotifForwardEnabledDidChange() }
    }
    var isScreenGateEnabled: Bool {
        didSet { isScreenGateEnabledDidChange() }
    }
    var isDndSyncEnabled: Bool {
        didSet { isDndSyncEnabledDidChange() }
    }
    var showSoundProfileBadge: Bool {
        didSet { showSoundProfileBadgeDidChange() }
    }
    var isQuietHoursEnabled: Bool {
        didSet { isQuietHoursEnabledDidChange() }
    }
    var quietStartHour: Int {
        didSet { quietStartHourDidChange() }
    }
    var quietEndHour: Int {
        didSet { quietEndHourDidChange() }
    }
    var isMirrorTopAppsEnabled: Bool = true {
        didSet { isMirrorTopAppsEnabledDidChange() }
    }
    var isSpotlightAppsEnabled: Bool = true {
        didSet { isSpotlightAppsEnabledDidChange() }
    }
    var phoneHttpPort: Int = 0 {
        didSet { phoneHttpPortDidChange(oldValue: oldValue) }
    }
    var autoConnect: Bool {
        didSet { autoConnectDidChange() }
    }
    var aiAgentControlEnabled: Bool {
        didSet { aiAgentControlEnabledDidChange() }
    }
    var macShareEnabled: Bool {
        didSet { macShareEnabledDidChange() }
    }
    var macShareReadOnly: Bool {
        didSet { macShareReadOnlyDidChange() }
    }
    var macShareRequireUnlocked: Bool {
        didSet { macShareRequireUnlockedDidChange() }
    }
    var macShareScopeRaw: String {
        didSet { macShareScopeRawDidChange() }
    }
    var macShareCustomPath: String? {
        didSet { macShareCustomPathDidChange() }
    }
    var autoUpdatePhoneApp: Bool {
        didSet { autoUpdatePhoneAppDidChange() }
    }
    var autoGattConnect: Bool {
        didSet { autoGattConnectDidChange() }
    }
    var isBleHighTxPowerEnabled: Bool {
        didSet { isBleHighTxPowerEnabledDidChange() }
    }
    var timeout: Double {
        didSet { timeoutDidChange() }
    }

    var isInQuietHours: Bool {
        guard isQuietHoursEnabled else { return false }
        let hour = Calendar.current.component(.hour, from: Date())
        if quietStartHour == quietEndHour { return false }
        if quietStartHour < quietEndHour {
            return hour >= quietStartHour && hour < quietEndHour
        } else {
            return hour >= quietStartHour || hour < quietEndHour
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        useLiveActivitiesForPills = defaults.object(forKey: Keys.useLiveActivitiesForPills) as? Bool ?? true
        autoConnect = defaults.bool(forKey: Keys.autoConnect)
        aiAgentControlEnabled = defaults.bool(forKey: Keys.aiAgentControlEnabled)
        isAutoVideoHandoverEnabled = defaults.bool(forKey: Keys.autoVideoHandover)
        let savedOfferTTL = defaults.integer(forKey: Keys.streamOfferTTLMinutes)
        streamOfferTTLMinutes = AppModel.streamOfferTTLOptions.contains(savedOfferTTL) ? savedOfferTTL : 2
        let savedIdle = defaults.integer(forKey: Keys.streamIdleMinutes)
        streamIdleMinutes = AppModel.streamIdleOptions.contains(savedIdle) ? savedIdle : 5
        streamCancelOnResume = defaults.bool(forKey: Keys.streamCancelOnResume)
        streamSendResumePos = defaults.bool(forKey: Keys.streamSendResumePos)
        streamHoldSleep = defaults.bool(forKey: Keys.streamHoldSleep)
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
        mirrorAutoPocketDelay = AppModel.mirrorAutoPocketDelayOptions.contains(storedPocketDelay)
            ? storedPocketDelay
            : 15
        isMirrorPocketAutoHideEnabled = defaults.object(forKey: Keys.mirrorPocketAutoHide) as? Bool ?? true
        let storedPocketAutoHideDelay = defaults.object(forKey: Keys.mirrorPocketAutoHideDelay) as? Int ?? 5
        mirrorPocketAutoHideDelay = AppModel.mirrorPocketAutoHideDelayOptions.contains(storedPocketAutoHideDelay)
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
        autoUpdatePhoneApp = defaults.bool(forKey: Keys.autoUpdatePhoneApp)
        autoGattConnect = defaults.object(forKey: Keys.autoGattConnect) as? Bool ?? true
        isBleHighTxPowerEnabled = defaults.bool(forKey: Keys.bleHighTxPower)
        timeout = defaults.double(forKey: Keys.timeout) > 0 ? defaults.double(forKey: Keys.timeout) : BleProtocol.defaultTimeout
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
        headlessIdleMinutes = AppModel.headlessIdleOptions.contains(savedHeadlessIdle) ? savedHeadlessIdle : 30
        let savedHeadlessSettle = defaults.integer(forKey: Keys.headlessSettleSeconds)
        headlessSettleSeconds = AppModel.headlessSettleOptions.contains(savedHeadlessSettle) ? savedHeadlessSettle : 5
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
        isMirrorTopAppsEnabled = defaults.object(forKey: Keys.mirrorTopAppsEnabled) as? Bool ?? true
        isSpotlightAppsEnabled = defaults.object(forKey: Keys.spotlightAppsEnabled) as? Bool ?? true
    }
}
