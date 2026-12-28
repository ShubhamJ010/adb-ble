import Foundation

extension AppModel {
    static var defaultRegistrations: [String: Any] {
        [

            Keys.linkNotify: true,
            Keys.linkPreviews: true,
            Keys.syncClipboardImages: true,
            Keys.autoGattConnect: true,
            Keys.bleHighTxPower: false,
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
        ]
    }
}
