import AdbBleControl
import AppKit
import CoreBluetooth
import CryptoKit
import Foundation
import Network
import Observation

@Observable
final class AppModelSettingsStore {
    var isNotificationsPresented: Bool = false
    var endpoint: Endpoint?
    var streamOfferTTLMinutes: Int = 2
    var streamIdleMinutes: Int = 5
    var streamCancelOnResume: Bool = true
    var streamSendResumePos: Bool = true
    var isAutoVideoHandoverEnabled: Bool
    var isMirrorHoverFocusEnabled: Bool
    var isMirrorScreenOffEnabled: Bool
    var isMirrorAlwaysOnTop: Bool
    var isMirrorMicForwardingEnabled: Bool
    var isMirrorCloseAppOnExitEnabled: Bool
    var isMirrorDockIconEnabled: Bool
    var mirrorQualityRaw: String
    var mirrorSizeRaw: String
    var useLiveActivitiesForPills: Bool
    var isMirrorAutoPocketEnabled: Bool
    var isMirrorPocketAlwaysEnabled: Bool
    var mirrorAutoPocketDelay: Int
    var isMirrorPocketAutoHideEnabled: Bool
    var mirrorPocketAutoHideDelay: Int
    var mirrorScreenshotFolderRaw: String
    var mirrorScreenshotCustomPath: String?
    var isMirrorScreenshotRevealEnabled: Bool
    var isMacMediaMirrorEnabled: Bool
    var isPhoneMediaMirrorEnabled: Bool = true
    var isPhoneNowPlayingBridgeEnabled: Bool = true
    var isAutoAcceptSharesEnabled: Bool
    var isHeadlessSyncNotifyEnabled: Bool = true
    var isFolderSyncAutoOpenEnabled: Bool = false
    var headlessIdleMinutes: Int = 30
    var headlessSettleSeconds: Int = 5
    var isAutoMountStorageEnabled: Bool
    var isInstallSharedApksEnabled: Bool
    var isPreviewReceivedFilesEnabled: Bool
    var isAutoCopySharedImageEnabled: Bool
    var isSmartAutoSync: Bool
    var isClipboardNotifyEnabled: Bool
    var isLinkNotifyEnabled: Bool
    var isLinkPreviewsEnabled: Bool
    var isSyncClipboardImagesEnabled: Bool
    var isClipScreenGateEnabled: Bool
    var isAutoSyncScreenshotsEnabled: Bool
    var isNotifForwardEnabled: Bool
    var isScreenGateEnabled: Bool
    var isDndSyncEnabled: Bool
    var showSoundProfileBadge: Bool
    var isQuietHoursEnabled: Bool
    var quietStartHour: Int
    var quietEndHour: Int
    var isMirrorTopAppsEnabled: Bool = true
    var isSpotlightAppsEnabled: Bool = true
    var phoneHttpPort: Int = 0
    var autoConnect: Bool
    var aiAgentControlEnabled: Bool
    var macShareEnabled: Bool
    var macShareReadOnly: Bool
    var macShareRequireUnlocked: Bool
    var macShareScopeRaw: String
    var macShareCustomPath: String?
    var autoUpdatePhoneApp: Bool
    var autoGattConnect: Bool
    var isBleHighTxPowerEnabled: Bool
    var timeout: Double

    init(defaults: UserDefaults) {
        useLiveActivitiesForPills = defaults.object(forKey: AppModel.Keys.useLiveActivitiesForPills) as? Bool ?? true
        autoConnect = defaults.bool(forKey: AppModel.Keys.autoConnect)
        aiAgentControlEnabled = defaults.bool(forKey: AppModel.Keys.aiAgentControlEnabled)
        isAutoVideoHandoverEnabled = defaults.bool(forKey: AppModel.Keys.autoVideoHandover)
        let savedOfferTTL = defaults.integer(forKey: AppModel.Keys.streamOfferTTLMinutes)
        streamOfferTTLMinutes = AppModel.streamOfferTTLOptions.contains(savedOfferTTL) ? savedOfferTTL : 2
        let savedIdle = defaults.integer(forKey: AppModel.Keys.streamIdleMinutes)
        streamIdleMinutes = AppModel.streamIdleOptions.contains(savedIdle) ? savedIdle : 5
        streamCancelOnResume = defaults.bool(forKey: AppModel.Keys.streamCancelOnResume)
        streamSendResumePos = defaults.bool(forKey: AppModel.Keys.streamSendResumePos)
        isMacMediaMirrorEnabled = defaults.bool(forKey: AppModel.Keys.macMediaMirror)
        isPhoneMediaMirrorEnabled = defaults.bool(forKey: AppModel.Keys.phoneMediaMirror)
        isPhoneNowPlayingBridgeEnabled = defaults.bool(forKey: AppModel.Keys.phoneNowPlayingBridge)
        isMirrorHoverFocusEnabled = defaults.object(forKey: AppModel.Keys.mirrorHoverFocus) as? Bool ?? true
        isMirrorScreenOffEnabled = defaults.object(forKey: AppModel.Keys.mirrorScreenOff) as? Bool ?? true
        isMirrorAlwaysOnTop = defaults.object(forKey: AppModel.Keys.mirrorAlwaysOnTop) as? Bool ?? true
        isMirrorMicForwardingEnabled = defaults.bool(forKey: AppModel.Keys.mirrorMicForwarding)
        isMirrorCloseAppOnExitEnabled = defaults.object(forKey: AppModel.Keys.mirrorCloseAppOnExit) as? Bool ?? true
        isMirrorDockIconEnabled = defaults.bool(forKey: AppModel.Keys.mirrorDockIcon)
        mirrorQualityRaw = defaults.string(forKey: AppModel.Keys.mirrorQuality) ?? "auto"
        mirrorSizeRaw = defaults.string(forKey: AppModel.Keys.mirrorSize) ?? "m"
        isMirrorAutoPocketEnabled = defaults.object(forKey: AppModel.Keys.mirrorAutoPocket) as? Bool ?? true
        isMirrorPocketAlwaysEnabled = defaults.bool(forKey: AppModel.Keys.mirrorPocketAlways)
        let storedPocketDelay = defaults.object(forKey: AppModel.Keys.mirrorAutoPocketDelay) as? Int ?? 15
        mirrorAutoPocketDelay = AppModel.mirrorAutoPocketDelayOptions.contains(storedPocketDelay)
            ? storedPocketDelay
            : 15
        isMirrorPocketAutoHideEnabled = defaults.object(forKey: AppModel.Keys.mirrorPocketAutoHide) as? Bool ?? true
        let storedPocketAutoHideDelay = defaults.object(forKey: AppModel.Keys.mirrorPocketAutoHideDelay) as? Int ?? 5
        mirrorPocketAutoHideDelay = AppModel.mirrorPocketAutoHideDelayOptions.contains(storedPocketAutoHideDelay)
            ? storedPocketAutoHideDelay
            : 5
        let storedShotFolder = defaults.string(forKey: AppModel.Keys.mirrorScreenshotFolder) ?? ""
        mirrorScreenshotFolderRaw = AppModel.MirrorScreenshotFolder(rawValue: storedShotFolder)?.rawValue
            ?? AppModel.MirrorScreenshotFolder.system.rawValue
        mirrorScreenshotCustomPath = defaults.string(forKey: AppModel.Keys.mirrorScreenshotCustomPath)
        isMirrorScreenshotRevealEnabled = defaults.bool(forKey: AppModel.Keys.mirrorScreenshotReveal)
        macShareEnabled = defaults.bool(forKey: AppModel.Keys.macShareEnabled)
        macShareReadOnly = defaults.bool(forKey: AppModel.Keys.macShareReadOnly)
        macShareRequireUnlocked = defaults.bool(forKey: AppModel.Keys.macShareRequireUnlocked)
        macShareScopeRaw = defaults.string(forKey: AppModel.Keys.macShareScope) ?? LocalMacFs.Scope.curated.rawValue
        macShareCustomPath = defaults.string(forKey: AppModel.Keys.macShareCustomPath)
        autoUpdatePhoneApp = defaults.bool(forKey: AppModel.Keys.autoUpdatePhoneApp)
        let storedAutoGatt = defaults.object(forKey: AppModel.Keys.autoGattConnect) as? Bool ?? true
        autoGattConnect = storedAutoGatt
        isBleHighTxPowerEnabled = defaults.bool(forKey: AppModel.Keys.bleHighTxPower)
        let storedTimeout = defaults.double(forKey: AppModel.Keys.timeout)
        timeout = storedTimeout > 0 ? storedTimeout : BleProtocol.defaultTimeout
        // The old standalone always-on toggle is folded into Smart Auto Sync.
        isSmartAutoSync = defaults.bool(forKey: AppModel.Keys.smartAutoSync)
            || defaults.bool(forKey: AppModel.Keys.legacySmartAlwaysOn)
        isClipboardNotifyEnabled = defaults.bool(forKey: AppModel.Keys.clipboardNotify)
        isLinkNotifyEnabled = defaults.object(forKey: AppModel.Keys.linkNotify) as? Bool ?? true
        isLinkPreviewsEnabled = defaults.object(forKey: AppModel.Keys.linkPreviews) as? Bool ?? true
        let syncImagesEnabled = defaults.object(forKey: AppModel.Keys.syncClipboardImages) as? Bool ?? true
        isSyncClipboardImagesEnabled = syncImagesEnabled
        isAutoSyncScreenshotsEnabled = syncImagesEnabled
            && defaults.bool(forKey: AppModel.Keys.autoSyncScreenshots)
        isClipScreenGateEnabled = defaults.bool(forKey: AppModel.Keys.clipScreenGate)
        isAutoAcceptSharesEnabled = defaults.object(forKey: AppModel.Keys.autoAcceptShares) as? Bool ?? true
        isAutoMountStorageEnabled = defaults.bool(forKey: AppModel.Keys.autoMountStorage)
        isHeadlessSyncNotifyEnabled = defaults.bool(forKey: AppModel.Keys.headlessSyncNotify)
        isFolderSyncAutoOpenEnabled = defaults.bool(forKey: AppModel.Keys.folderSyncAutoOpen)
        let savedHeadlessIdle = defaults.integer(forKey: AppModel.Keys.headlessIdleMinutes)
        headlessIdleMinutes = AppModel.headlessIdleOptions.contains(savedHeadlessIdle) ? savedHeadlessIdle : 30
        let savedHeadlessSettle = defaults.integer(forKey: AppModel.Keys.headlessSettleSeconds)
        headlessSettleSeconds = AppModel.headlessSettleOptions.contains(savedHeadlessSettle) ? savedHeadlessSettle : 5
        isInstallSharedApksEnabled = defaults.object(forKey: AppModel.Keys.installSharedApks) as? Bool ?? true
        isPreviewReceivedFilesEnabled = defaults.object(forKey: AppModel.Keys.previewReceivedFiles) as? Bool ?? true
        isAutoCopySharedImageEnabled = defaults.bool(forKey: AppModel.Keys.autoCopySharedImage)
        isNotifForwardEnabled = defaults.bool(forKey: AppModel.Keys.notifForwardEnabled)
        isScreenGateEnabled = defaults.object(forKey: AppModel.Keys.screenGateEnabled) as? Bool ?? true
        isDndSyncEnabled = defaults.object(forKey: AppModel.Keys.dndSyncEnabled) as? Bool ?? true
        showSoundProfileBadge = defaults.object(forKey: AppModel.Keys.showSoundProfileBadge) as? Bool ?? true
        isQuietHoursEnabled = defaults.bool(forKey: AppModel.Keys.quietHoursEnabled)
        let qs = defaults.object(forKey: AppModel.Keys.quietStartHour) as? Int
        let qe = defaults.object(forKey: AppModel.Keys.quietEndHour) as? Int
        quietStartHour = qs ?? 22
        quietEndHour = qe ?? 7
        isMirrorTopAppsEnabled = defaults.object(forKey: AppModel.Keys.mirrorTopAppsEnabled) as? Bool ?? true
        isSpotlightAppsEnabled = defaults.object(forKey: AppModel.Keys.spotlightAppsEnabled) as? Bool ?? true
    }
}
