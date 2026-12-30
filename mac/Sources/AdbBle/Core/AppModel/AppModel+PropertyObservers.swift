extension AppModel {
    func endpointDidChange(oldValue: Endpoint?) {

            // Single cache point: every usable endpoint assignment persists
            // for next launch. Portless resets never overwrite the cache.
            if let endpoint, endpoint.isUsable, endpoint != oldValue {
                cachedAdbEndpoint = endpoint
                AdbEndpointCache.save(endpoint, to: adbEndpointCacheURL)
            }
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
    func isAutoVideoHandoverEnabledDidChange() {

            defaults.set(isAutoVideoHandoverEnabled, forKey: Keys.autoVideoHandover)
            stream.applyMediaWatcherState()
            appendLog("auto video handover \(isAutoVideoHandoverEnabled ? "on" : "off")")
    }
    func isMirrorHoverFocusEnabledDidChange() {

            defaults.set(isMirrorHoverFocusEnabled, forKey: Keys.mirrorHoverFocus)
    }
    func isMirrorScreenOffEnabledDidChange() {

            defaults.set(isMirrorScreenOffEnabled, forKey: Keys.mirrorScreenOff)
            if device.isMirrorLive && !device.isMirrorPocketed && link.isGattConnected {
                device.onMirrorDisplayPower?(!isMirrorScreenOffEnabled, 0)
            }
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
            applyMacMediaMirrorState()
            appendLog("mac media mirror \(isMacMediaMirrorEnabled ? "on" : "off")")
    }
    func isPhoneMediaMirrorEnabledDidChange() {

            defaults.set(isPhoneMediaMirrorEnabled, forKey: Keys.phoneMediaMirror)
            if !isPhoneMediaMirrorEnabled {
                media.mediaState = nil
                MacNowPlayingBridge.shared.clear()
            }
            appendLog("phone media mirror \(isPhoneMediaMirrorEnabled ? "on" : "off")")
    }
    func isPhoneNowPlayingBridgeEnabledDidChange() {

            defaults.set(isPhoneNowPlayingBridgeEnabled, forKey: Keys.phoneNowPlayingBridge)
            if isPhoneNowPlayingBridgeEnabled, let mediaState = media.mediaState, isPhoneMediaMirrorEnabled {
                MacNowPlayingBridge.shared.update(media: media.mediaState)
            } else if !isPhoneNowPlayingBridgeEnabled {
                MacNowPlayingBridge.shared.clear()
            }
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
            ble.writeNotifCommand(opcode: 0x06, body: ["autoCopySharedImage": isAutoCopySharedImageEnabled])
    }
    func isSmartAutoSyncDidChange() {

            defaults.set(isSmartAutoSync, forKey: Keys.smartAutoSync)
            link.applySmartSyncState()
    }
    func isClipboardNotifyEnabledDidChange() {

            defaults.set(isClipboardNotifyEnabled, forKey: Keys.clipboardNotify)
            ble.setPasteboardNotificationEnabled(isClipboardNotifyEnabled)
    }
    func isLinkNotifyEnabledDidChange() {

            defaults.set(isLinkNotifyEnabled, forKey: Keys.linkNotify)
            link.applySmartSyncState()
    }
    func isLinkPreviewsEnabledDidChange() {

            defaults.set(isLinkPreviewsEnabled, forKey: Keys.linkPreviews)
            clipboard.linkPreviewEpoch &+= 1
    }
    func isSyncClipboardImagesEnabledDidChange() {

            defaults.set(isSyncClipboardImagesEnabled, forKey: Keys.syncClipboardImages)
            ble.syncClipboardImagesEnabled = isSyncClipboardImagesEnabled
            ble.writeClipboardImageSyncEnabled(isSyncClipboardImagesEnabled)
            if !isSyncClipboardImagesEnabled && isAutoSyncScreenshotsEnabled {
                isAutoSyncScreenshotsEnabled = false
            }
    }
    func isClipScreenGateEnabledDidChange() {

            defaults.set(isClipScreenGateEnabled, forKey: Keys.clipScreenGate)
            syncPhoneNotifSettings()
    }
    func isAutoSyncScreenshotsEnabledDidChange() {

            let enabled = isSyncClipboardImagesEnabled && isAutoSyncScreenshotsEnabled
            defaults.set(enabled, forKey: Keys.autoSyncScreenshots)
            if isAutoSyncScreenshotsEnabled != enabled {
                isAutoSyncScreenshotsEnabled = enabled
            } else {
                ble.writeScreenshotSyncEnabled(enabled)
            }
    }
    func isNotifForwardEnabledDidChange() {

            defaults.set(isNotifForwardEnabled, forKey: Keys.notifForwardEnabled)
            link.applySmartSyncState()
    }
    func isScreenGateEnabledDidChange() {

            defaults.set(isScreenGateEnabled, forKey: Keys.screenGateEnabled)
            syncPhoneNotifSettings()
    }
    func isDndSyncEnabledDidChange() {

            defaults.set(isDndSyncEnabled, forKey: Keys.dndSyncEnabled)
            syncPhoneNotifSettings()
    }
    func showSoundProfileBadgeDidChange() {
 defaults.set(showSoundProfileBadge, forKey: Keys.showSoundProfileBadge)
    }
    func isQuietHoursEnabledDidChange() {

            defaults.set(isQuietHoursEnabled, forKey: Keys.quietHoursEnabled)
            if !isInQuietHours {
                PhoneNotificationBanners.shared.flushQuietQueueIfNeeded(inQuietHours: false)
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
            if isSpotlightAppsEnabled {
                if link.isGattConnected {
                    SpotlightAppIndexer.shared.sync(apps: appList.phoneInstalledApps, deviceName: device.deviceName ?? "Android")
                    if appList.phoneInstalledApps.isEmpty { syncInstalledApps() }
                }
            } else {
                SpotlightAppIndexer.shared.clear()
            }
    }
    func autoConnectDidChange() {
 defaults.set(autoConnect, forKey: Keys.autoConnect)
    }
    func aiAgentControlEnabledDidChange() {

            defaults.set(aiAgentControlEnabled, forKey: Keys.aiAgentControlEnabled)
            applyControlServerState()
    }
    func macShareEnabledDidChange() {

            defaults.set(macShareEnabled, forKey: Keys.macShareEnabled)
            syncMacShare()
    }
    func macShareReadOnlyDidChange() {

            defaults.set(macShareReadOnly, forKey: Keys.macShareReadOnly)
            macShare.macShareServer?.isReadOnly = macShareReadOnly
    }
    func macShareRequireUnlockedDidChange() {

            defaults.set(macShareRequireUnlocked, forKey: Keys.macShareRequireUnlocked)
            refreshMacShareGate()
    }
    func macShareScopeRawDidChange() {

            defaults.set(macShareScopeRaw, forKey: Keys.macShareScope)
            restartMacShareIfServing()
    }
    func macShareCustomPathDidChange() {

            defaults.set(macShareCustomPath, forKey: Keys.macShareCustomPath)
            restartMacShareIfServing()
    }
    func autoUpdatePhoneAppDidChange() {

            defaults.set(autoUpdatePhoneApp, forKey: Keys.autoUpdatePhoneApp)
            appendLog("automatic Android app updates \(autoUpdatePhoneApp ? "on" : "off")")
            if autoUpdatePhoneApp {
                maybeAutoUpdatePhoneApp()
            }
    }
    func autoGattConnectDidChange() {

            defaults.set(autoGattConnect, forKey: Keys.autoGattConnect)
            ble.autoGattConnect = autoGattConnect
            link.applySmartSyncState()
            if autoGattConnect && !link.isGattConnected {
                link.connectGatt()
            } else if !link.wantsLiveLink && link.isGattConnected {
                ble.disconnectGatt()
            }
            appendLog("auto gatt connect \(autoGattConnect ? "on" : "off")")
    }
    func isBleHighTxPowerEnabledDidChange() {

            defaults.set(isBleHighTxPowerEnabled, forKey: Keys.bleHighTxPower)
            ble.writeNotifCommand(opcode: 0x06, body: ["bleHighTxPower": isBleHighTxPowerEnabled])
    }
    func timeoutDidChange() {
 defaults.set(timeout, forKey: Keys.timeout)
    }
    func isNotificationsPresentedDidChange() {
        if isNotificationsPresented {
            clearMenuBarNotifications()
        }
    }

    func phoneHttpPortDidChange(oldValue: Int) {
        if phoneHttpPort > 0 && oldValue != phoneHttpPort && appList.phoneInstalledApps.isEmpty {
            syncInstalledApps()
        }
    }
}
