import Foundation

extension LinkStore {
    func handleReply(_ endpoint: Endpoint, rssi: Int, name: String?) {
        stopProbing()
        device.rssi = rssi

        if endpoint.isDiscovered {
            let keepExistingAdbPort = device.isAdbConnected
                && !endpoint.hasAdb
                && self.endpoint?.ip == endpoint.ip
                && self.endpoint?.hasAdb == true
            if !keepExistingAdbPort {
                self.endpoint = endpoint
            }
        }
        if let name, !name.isEmpty {
            let chosen = ble.activePeripheralName ?? name
            device.deviceName = chosen
            if chosen.caseInsensitiveCompare("Android") != .orderedSame {
                setup.updateFriendlyName(chosen, forIP: endpoint.ip)
            }
        }
        if deviceSwitch.switchingIdentity != nil {
            deviceSwitch.finish(matched: true)
        }
        device.lastSync = Date()
        device.errorText = nil

        if endpoint.hasAdb {
            appendLog("found \(endpoint.address) · \(rssi) dBm")
            // ADB is independent of the BLE link: only the Auto ADB setting
            // starts a connection, and never on top of an on-demand session.
            if autoConnect, !device.isAdbConnected, !device.isAdbConnecting, !onDemand.isOnDemandAdbBusy,
               !device.isAdbAutoConnectBlocked {
                device.adbConnect()
            }
        } else if endpoint.isDiscovered {
            appendLog("found \(endpoint.ip) · \(rssi) dBm")
            // Try the cached port for this phone's IP before asking the phone
            // to re-enable wireless ADB; a failed cached connect fetches fresh.
            if autoConnect, !device.isAdbConnected, !device.isAdbConnecting, !onDemand.isOnDemandAdbBusy,
               !device.isAdbAutoConnectBlocked, device.usableCachedAdbEndpoint?.ip == endpoint.ip {
                device.adbConnect()
            }
        } else {
            appendLog("found Android · \(rssi) dBm")
        }
        // The discovery callback owns GATT connect for every probe, so no
        // second connect is started here (it queued duplicate completions).
    }

    func handleGattStatus(_ connected: Bool) {
        let wasConnected = isGattConnected
        isGattConnected = connected
        // MediaRemote helper follows the link: start on connect, stop on drop.
        media.updateMediaRemoteHelper()
        if !connected {
            prepareForDisconnect(wasConnected: wasConnected)
        }
        // Log the transition only once, not on every repeated status callback.
        if connected, !wasConnected, clipboard.isRefreshing {
            appendLog("link up · reading history…")
        }
        if connected, !wasConnected {
            folderSyncSession.triggerOnConnectFolderSyncs()
        }
        if connected, isSmartAutoSync {
            clipboard.pullLatestPhoneClipOnReconnect()
        }
        if connected {
            clipboard.refreshClipHistory()
        }
        // Phone→Mac WebDAV share exists only while this BLE link is live.
        macShare.syncMacShare()
        if connected {
            handleLinkConnectedTransition()
        } else {
            handleLinkDisconnectedTransition(wasConnected: wasConnected)
        }
        guard wantsLiveLink else {
            smartLinkPhase = .off
            return
        }
        advanceSmartLinkPhase(connected: connected, wasConnected: wasConnected)
        if connected, !wasConnected, isAutoMountStorageEnabled, !storage.isStorageMounted, !storage.isStorageBusy {
            storage.mountStorage()
        }
    }

    private func prepareForDisconnect(wasConnected: Bool) {
        stream.stopStream(sendCancel: false)
        caffeinate.stop(reason: "BLE disconnected")
        device.adbRefreshTimeoutWork?.cancel()
        device.adbRefreshTimeoutWork = nil
        device.isAdbRefreshing = false
        if wasConnected {
            // One replay per drop, so a parked op cannot loop forever.
            reconnectRetryBudget = 1
        }
    }

    private func handleLinkConnectedTransition() {
        if isMacMediaMirrorEnabled { media.mediaRemoteSource.refresh() }
        ble.writeClipboardImageSyncEnabled(isSyncClipboardImagesEnabled)
        ble.writeScreenshotSyncEnabled(isAutoSyncScreenshotsEnabled)
        if device.isAdbConnected {
            ble.reportAdbConnectionState(true)
        }
        if device.isMirrorLive {
            ble.reportMirrorState(true)
            if isMirrorScreenOffEnabled && !device.isMirrorPocketed {
                device.onMirrorDisplayPower?(false, 0)
            }
        }
        if isNotifForwardEnabled {
            notifications.syncPhoneNotifSettings()
        } else {
            notifications.syncConfigWhenForwardingDisabled()
        }
        appList.syncInstalledApps()
    }

    private func handleLinkDisconnectedTransition(wasConnected: Bool) {
        folderSyncSession.cancelFolderSyncWakeup()
        if wasConnected && device.isMirrorLive && isMirrorScreenOffEnabled {
            device.onMirrorDisplayPower?(true, 0)
        }
        SpotlightAppIndexer.shared.clear()
        appList.installedAppsVersion = nil
        phoneHttpPort = 0
        notifications.clearOtherActiveNotifs()
        notifications.isPhoneScreenOn = false
        notifications.isPhoneLocked = false
        notifications.phoneLockStateKnown = false
        macShare.setMacSharePhoneScreen(false)
        notifications.activeCall = nil
        media.mediaState = nil
        media.macMediaState = nil
        media.macMediaKey = nil
        MacNowPlayingBridge.shared.clear()
        device.resetTelemetry()
        device.adbState = .unknown
    }
}
