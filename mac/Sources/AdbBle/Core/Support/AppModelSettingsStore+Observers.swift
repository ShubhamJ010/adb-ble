import Foundation

extension AppModelSettingsStore {
    func isNotificationsPresentedDidChange() {
        guard isNotificationsPresented, let d = dependencies else { return }
        d.notificationsClearMenuBarNotifications()
    }

    func endpointDidChange(oldValue: Endpoint?) {
        guard let d = dependencies, let endpoint, endpoint.isUsable, endpoint != oldValue else { return }
        d.updateCachedAdbEndpoint(endpoint)
    }

    func streamOfferTTLMinutesDidChange() {
        defaults.set(streamOfferTTLMinutes, forKey: Keys.streamOfferTTLMinutes)
    }

    func streamIdleMinutesDidChange() {
        defaults.set(streamIdleMinutes, forKey: Keys.streamIdleMinutes)
    }

    func streamCancelOnResumeDidChange() {
        defaults.set(streamCancelOnResume, forKey: Keys.streamCancelOnResume)
    }

    func streamSendResumePosDidChange() {
        defaults.set(streamSendResumePos, forKey: Keys.streamSendResumePos)
    }

    func streamHoldSleepDidChange() {
        defaults.set(streamHoldSleep, forKey: Keys.streamHoldSleep)
        dependencies?.streamApplyMediaWatcherState()
    }

    func isAutoVideoHandoverEnabledDidChange() {
        defaults.set(isAutoVideoHandoverEnabled, forKey: Keys.autoVideoHandover)
        dependencies?.streamApplyMediaWatcherState()
        dependencies?.log("auto video handover \(isAutoVideoHandoverEnabled ? "on" : "off")")
    }

    func isMirrorHoverFocusEnabledDidChange() {
        defaults.set(isMirrorHoverFocusEnabled, forKey: Keys.mirrorHoverFocus)
    }

    func isMirrorScreenOffEnabledDidChange() {
        defaults.set(isMirrorScreenOffEnabled, forKey: Keys.mirrorScreenOff)
        guard let d = dependencies, d.isMirrorDisplayActive() else { return }
        d.mirrorDisplayPower(!isMirrorScreenOffEnabled, 0)
    }

    func isMirrorAlwaysOnTopDidChange() {
        defaults.set(isMirrorAlwaysOnTop, forKey: Keys.mirrorAlwaysOnTop)
    }

    func isMirrorMicForwardingEnabledDidChange() {
        defaults.set(isMirrorMicForwardingEnabled, forKey: Keys.mirrorMicForwarding)
    }

    func isMirrorCloseAppOnExitEnabledDidChange() {
        defaults.set(isMirrorCloseAppOnExitEnabled, forKey: Keys.mirrorCloseAppOnExit)
    }

    func isMirrorDockIconEnabledDidChange() {
        defaults.set(isMirrorDockIconEnabled, forKey: Keys.mirrorDockIcon)
    }

    func mirrorQualityRawDidChange() {
        defaults.set(mirrorQualityRaw, forKey: Keys.mirrorQuality)
    }

    func mirrorSizeRawDidChange() {
        defaults.set(mirrorSizeRaw, forKey: Keys.mirrorSize)
    }

    func useLiveActivitiesForPillsDidChange() {
        defaults.set(useLiveActivitiesForPills, forKey: Keys.useLiveActivitiesForPills)
    }

    func isMirrorAutoPocketEnabledDidChange() {
        defaults.set(isMirrorAutoPocketEnabled, forKey: Keys.mirrorAutoPocket)
    }

    func isMirrorPocketAlwaysEnabledDidChange() {
        defaults.set(isMirrorPocketAlwaysEnabled, forKey: Keys.mirrorPocketAlways)
    }

    func mirrorAutoPocketDelayDidChange() {
        defaults.set(mirrorAutoPocketDelay, forKey: Keys.mirrorAutoPocketDelay)
    }

    func isMirrorPocketAutoHideEnabledDidChange() {
        defaults.set(isMirrorPocketAutoHideEnabled, forKey: Keys.mirrorPocketAutoHide)
    }

    func mirrorPocketAutoHideDelayDidChange() {
        defaults.set(mirrorPocketAutoHideDelay, forKey: Keys.mirrorPocketAutoHideDelay)
    }

    func mirrorScreenshotFolderRawDidChange() {
        defaults.set(mirrorScreenshotFolderRaw, forKey: Keys.mirrorScreenshotFolder)
    }

    func mirrorScreenshotCustomPathDidChange() {
        if let path = mirrorScreenshotCustomPath {
            defaults.set(path, forKey: Keys.mirrorScreenshotCustomPath)
        } else {
            defaults.removeObject(forKey: Keys.mirrorScreenshotCustomPath)
        }
    }

    func isMirrorScreenshotRevealEnabledDidChange() {
        defaults.set(isMirrorScreenshotRevealEnabled, forKey: Keys.mirrorScreenshotReveal)
    }

    func isMacMediaMirrorEnabledDidChange() {
        defaults.set(isMacMediaMirrorEnabled, forKey: Keys.macMediaMirror)
        dependencies?.mediaApplyMacMediaMirrorState()
        dependencies?.log("mac media mirror \(isMacMediaMirrorEnabled ? "on" : "off")")
    }

    func isPhoneMediaMirrorEnabledDidChange() {
        defaults.set(isPhoneMediaMirrorEnabled, forKey: Keys.phoneMediaMirror)
        dependencies?.mediaPhoneMirrorEnabledChanged(isPhoneMediaMirrorEnabled)
        dependencies?.log("phone media mirror \(isPhoneMediaMirrorEnabled ? "on" : "off")")
    }

    func isPhoneNowPlayingBridgeEnabledDidChange() {
        defaults.set(isPhoneNowPlayingBridgeEnabled, forKey: Keys.phoneNowPlayingBridge)
        dependencies?.mediaNowPlayingBridgeEnabledChanged(
            isPhoneNowPlayingBridgeEnabled,
            isPhoneMediaMirrorEnabled
        )
    }

    func isAutoAcceptSharesEnabledDidChange() {
        defaults.set(isAutoAcceptSharesEnabled, forKey: Keys.autoAcceptShares)
    }

    func isHeadlessSyncNotifyEnabledDidChange() {
        defaults.set(isHeadlessSyncNotifyEnabled, forKey: Keys.headlessSyncNotify)
    }

    func isFolderSyncAutoOpenEnabledDidChange() {
        defaults.set(isFolderSyncAutoOpenEnabled, forKey: Keys.folderSyncAutoOpen)
    }

    func headlessIdleMinutesDidChange() {
        defaults.set(headlessIdleMinutes, forKey: Keys.headlessIdleMinutes)
    }

    func headlessSettleSecondsDidChange() {
        defaults.set(headlessSettleSeconds, forKey: Keys.headlessSettleSeconds)
    }

    func isAutoMountStorageEnabledDidChange() {
        defaults.set(isAutoMountStorageEnabled, forKey: Keys.autoMountStorage)
    }

    func isInstallSharedApksEnabledDidChange() {
        defaults.set(isInstallSharedApksEnabled, forKey: Keys.installSharedApks)
    }

    func isPreviewReceivedFilesEnabledDidChange() {
        defaults.set(isPreviewReceivedFilesEnabled, forKey: Keys.previewReceivedFiles)
    }

    func isAutoCopySharedImageEnabledDidChange() {
        defaults.set(isAutoCopySharedImageEnabled, forKey: Keys.autoCopySharedImage)
        dependencies?.bleWriteNotifCommand(0x06, ["autoCopySharedImage": isAutoCopySharedImageEnabled])
    }

    func isSmartAutoSyncDidChange() {
        defaults.set(isSmartAutoSync, forKey: Keys.smartAutoSync)
        dependencies?.linkApplySmartSyncState()
    }

    func isClipboardNotifyEnabledDidChange() {
        defaults.set(isClipboardNotifyEnabled, forKey: Keys.clipboardNotify)
        dependencies?.bleSetPasteboardNotificationEnabled(isClipboardNotifyEnabled)
    }

    func isLinkNotifyEnabledDidChange() {
        defaults.set(isLinkNotifyEnabled, forKey: Keys.linkNotify)
        dependencies?.linkApplySmartSyncState()
    }

    func isLinkPreviewsEnabledDidChange() {
        defaults.set(isLinkPreviewsEnabled, forKey: Keys.linkPreviews)
        dependencies?.bumpLinkPreviewEpoch()
    }

    func isSyncClipboardImagesEnabledDidChange() {
        defaults.set(isSyncClipboardImagesEnabled, forKey: Keys.syncClipboardImages)
        dependencies?.bleSetSyncClipboardImagesEnabled(isSyncClipboardImagesEnabled)
        dependencies?.bleWriteClipboardImageSyncEnabled(isSyncClipboardImagesEnabled)
        if !isSyncClipboardImagesEnabled && isAutoSyncScreenshotsEnabled {
            isAutoSyncScreenshotsEnabled = false
        }
    }

    func isClipScreenGateEnabledDidChange() {
        defaults.set(isClipScreenGateEnabled, forKey: Keys.clipScreenGate)
        dependencies?.notificationsSyncPhoneNotifSettings()
    }

    func isAutoSyncScreenshotsEnabledDidChange() {
        let enabled = isSyncClipboardImagesEnabled && isAutoSyncScreenshotsEnabled
        defaults.set(enabled, forKey: Keys.autoSyncScreenshots)
        if isAutoSyncScreenshotsEnabled != enabled {
            isAutoSyncScreenshotsEnabled = enabled
        } else {
            dependencies?.bleWriteScreenshotSyncEnabled(enabled)
        }
    }

    func isNotifForwardEnabledDidChange() {
        defaults.set(isNotifForwardEnabled, forKey: Keys.notifForwardEnabled)
        dependencies?.linkApplySmartSyncState()
    }

    func isScreenGateEnabledDidChange() {
        defaults.set(isScreenGateEnabled, forKey: Keys.screenGateEnabled)
        dependencies?.notificationsSyncPhoneNotifSettings()
    }

    func isDndSyncEnabledDidChange() {
        defaults.set(isDndSyncEnabled, forKey: Keys.dndSyncEnabled)
        dependencies?.notificationsSyncPhoneNotifSettings()
    }

    func showSoundProfileBadgeDidChange() {
        defaults.set(showSoundProfileBadge, forKey: Keys.showSoundProfileBadge)
    }

    func isQuietHoursEnabledDidChange() {
        defaults.set(isQuietHoursEnabled, forKey: Keys.quietHoursEnabled)
        if !isInQuietHours {
            dependencies?.flushQuietQueueIfNeeded(false)
        }
    }

    func quietStartHourDidChange() {
        defaults.set(quietStartHour, forKey: Keys.quietStartHour)
    }

    func quietEndHourDidChange() {
        defaults.set(quietEndHour, forKey: Keys.quietEndHour)
    }

    func isMirrorTopAppsEnabledDidChange() {
        defaults.set(isMirrorTopAppsEnabled, forKey: Keys.mirrorTopAppsEnabled)
    }

    func isSpotlightAppsEnabledDidChange() {
        defaults.set(isSpotlightAppsEnabled, forKey: Keys.spotlightAppsEnabled)
        dependencies?.spotlightSyncEnabledChanged(isSpotlightAppsEnabled)
    }

    func autoConnectDidChange() {
        defaults.set(autoConnect, forKey: Keys.autoConnect)
    }

    func aiAgentControlEnabledDidChange() {
        defaults.set(aiAgentControlEnabled, forKey: Keys.aiAgentControlEnabled)
        dependencies?.applyControlServerState()
    }

    func macShareEnabledDidChange() {
        defaults.set(macShareEnabled, forKey: Keys.macShareEnabled)
        dependencies?.macShareSync()
    }

    func macShareReadOnlyDidChange() {
        defaults.set(macShareReadOnly, forKey: Keys.macShareReadOnly)
        dependencies?.macShareSetReadOnly(macShareReadOnly)
    }

    func macShareRequireUnlockedDidChange() {
        defaults.set(macShareRequireUnlocked, forKey: Keys.macShareRequireUnlocked)
        dependencies?.macShareRefreshGate()
    }

    func macShareScopeRawDidChange() {
        defaults.set(macShareScopeRaw, forKey: Keys.macShareScope)
        dependencies?.macShareRestartIfServing()
    }

    func macShareCustomPathDidChange() {
        defaults.set(macShareCustomPath, forKey: Keys.macShareCustomPath)
        dependencies?.macShareRestartIfServing()
    }

    func autoUpdatePhoneAppDidChange() {
        defaults.set(autoUpdatePhoneApp, forKey: Keys.autoUpdatePhoneApp)
        dependencies?.log("automatic Android app updates \(autoUpdatePhoneApp ? "on" : "off")")
        if autoUpdatePhoneApp {
            dependencies?.maybeAutoUpdatePhoneApp()
        }
    }

    func autoGattConnectDidChange() {
        defaults.set(autoGattConnect, forKey: Keys.autoGattConnect)
        guard let d = dependencies else { return }
        d.bleSetAutoGattConnect(autoGattConnect)
        d.linkApplySmartSyncState()
        if autoGattConnect && !d.linkIsGattConnected() {
            d.linkConnectGatt()
        } else if !d.linkWantsLiveLink() && d.linkIsGattConnected() {
            d.bleDisconnectGatt()
        }
        d.log("auto gatt connect \(autoGattConnect ? "on" : "off")")
    }

    func isBleHighTxPowerEnabledDidChange() {
        defaults.set(isBleHighTxPowerEnabled, forKey: Keys.bleHighTxPower)
        dependencies?.bleWriteNotifCommand(0x06, ["bleHighTxPower": isBleHighTxPowerEnabled])
    }

    func timeoutDidChange() {
        defaults.set(timeout, forKey: Keys.timeout)
    }

    func phoneHttpPortDidChange(oldValue: Int) {
        guard let d = dependencies,
              phoneHttpPort > 0, oldValue != phoneHttpPort,
              d.phoneInstalledAppsEmpty() else { return }
        d.syncInstalledApps()
    }
}
