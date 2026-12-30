extension AppModel {
    func configureCallbacks() {
        configureStores()
        ble.syncClipboardImagesEnabled = settings.isSyncClipboardImagesEnabled
        ble.setNotifForwarding(settings.isNotifForwardEnabled)

        ble.onEndpoint = { [weak self] endpoint, rssi, name in
            self?.link.handleReply(endpoint, rssi: rssi, name: name)
        }
        ble.onTimeout = { [weak self] in
            self?.link.handleTimeout()
        }
        ble.onStateChange = { [weak self] state in
            self?.link.handleBluetoothStateChange(state)
        }
        ble.onPhoneClipReceived = { [weak self] envelope in
            self?.clipboard.handlePhoneClipNotify(envelope)
        }
        ble.onPhoneImageAvailable = { [weak self] port, size, sha256, psm, seq, ts in
            self?.clipboard.handlePhoneImageAvailable(
                port: port,
                size: size,
                sha256: sha256,
                psm: psm,
                seq: seq,
                lastCopiedAtMs: ts
            )
        }
        ble.onShareManifest = { [weak self] count in
            self?.transferStore.handleShareManifest(count)
        }
        ble.onImagePushPortReady = { [weak self] port, _ in
            guard let self else { return }
            if port > 0 { self.settings.phoneHttpPort = port }
        }
        ble.onMacImageDetected = { [weak self] rawData, mimeType in
            self?.clipboard.handleMacImageDetected(rawData, mimeType: mimeType)
        }
        ble.shouldHoldClipForPhone = { [weak self] in
            self?.clipboard.isPhoneClipHeldNow ?? false
        }
        ble.onClipHeld = { [weak self] text in
            self?.clipboard.holdPhoneClip(text)
        }
        ble.onMacClipCopied = { [weak self] text in
            guard let self else { return }
            self.clipboard.recordLocalMacText(text)
            guard text != self.clipboard.lastNotifiedClip else { return }
            self.clipboard.lastNotifiedClip = text
            self.notifications.notifyClipNotification(text, source: "Mac")
        }
        configureMirrorClipCallbacks()
        configureLinkCallbacks()
        configureNotificationAndMediaCallbacks()

    }
    private func configureMirrorClipCallbacks() {
        ble.onMacClipWhileMirrorLive = { [weak self] text in
            self?.device.onMirrorMacClip?(text)
        }
        ble.onClipPushed = { [weak self] text in
            self?.clipboard.recordLocalMacText(text)
        }
        ble.onAutoWriteFailed = { [weak self] text, err in
            self?.clipboard.handleAutoWriteFailed(text: text, error: err)
        }
        ble.prepareOutgoingClip = { [weak self] text, done in
            guard let self else { done(text); return }
            self.stream.stampCopiedLinkIfPlaying(text) { [weak self] outgoing, linkHint in
                done(outgoing)
                if let self, let hint = linkHint, self.link.isGattConnected {
                    self.ble.writeNotifCommand(opcode: BleProtocol.streamOpOffer, body: [
                        "url": hint.url.absoluteString,
                        "title": String(hint.title.prefix(60)),
                        "pos": hint.posSec,
                        "mime": "text/html"
                    ])
                }
            }
        }
    }

    private func configureLinkCallbacks() {
        ble.onGattStatusChange = { [weak self] connected in
            guard let self else { return }
            if connected, let btName = self.ble.activePeripheralName {
                self.device.deviceName = btName
                self.setup.updateFriendlyName(btName, forIP: self.settings.endpoint?.ip)
            }
            self.link.handleGattStatus(connected)
            self.events.recordBleStatus(connected: connected)
        }
        ble.onLinkLost = { [weak self] in
            self?.link.handleLinkLost()
        }
        ble.onNotifConfigReceived = { [weak self] dict in
            self?.notifications.handleNotifConfig(dict)
        }
        ble.onPhoneNotifReceived = { [weak self] dict in
            self?.notifications.handlePhoneNotif(dict)
        }
        ble.onPhoneNotifBatchReceived = { [weak self] arr in
            for item in arr { self?.notifications.handlePhoneNotif(item) }
        }
        ble.onPhoneNotifDelta = { [weak self] dict in
            self?.notifications.handlePhoneNotifDelta(dict)
        }
        ble.onPhoneNotifRemoved = { [weak self] nk in
            self?.notifications.handlePhoneNotifRemoved(nk)
        }
        ble.onPhoneCallState = { [weak self] dict in
            self?.notifications.handlePhoneCallState(dict)
        }
        ble.onPhoneMediaState = { [weak self] dict in
            self?.media.handlePhoneMediaState(dict)
        }
        ble.onMacMediaCommand = { [weak self] cmd in
            self?.media.macMediaCommand(cmd)
        }
        ble.onStreamOpened = { [weak self] dismissed in
            guard let self else { return }
            if dismissed {
                self.stream.stopStream(sendCancel: false)
            } else {
                self.stream.markStreamOpened()
            }
        }
        ble.onPhoneScreenState = { [weak self] on in
            self?.clipboard.updatePhoneScreenState(on)
        }
        ble.onPhoneBatteryNotification = { [weak self] pct, charging in
            guard let self, self.settings.isNotifForwardEnabled, !charging else { return }
            PhoneNotificationBanners.shared.showLowBatteryNotification(pct: pct)
            self.appendLog("Android battery low: \(pct)%")
        }
        ble.onTelemetryReceived = { [weak self] telemetry in
            guard let self else { return }
            self.device.applyTelemetry(telemetry)
            self.events.recordTelemetry(
                foregroundApp: telemetry.foregroundApp,
                previousApp: telemetry.previousApp,
                isScreenOn: telemetry.isScreenOn,
                isLocked: telemetry.isLocked,
                batteryPct: telemetry.batteryPct,
                isCharging: telemetry.isCharging
            )
        }
        ble.onEventReceived = { [weak self] topic, payload in
            self?.events.handleIncoming(topic: topic, payload: payload)
        }
        ble.onAdbState = { [weak self] state, wifiIp in
            self?.device.handleAdbState(state, wifiIp: wifiIp)
        }
    }



    private func configureNotificationAndMediaCallbacks() {
        PhoneNotificationBanners.shared.onReplyAction = { [weak self] nk, text in
            self?.notifications.replyToNotif(notifKey: nk, text: text)
        }
        PhoneNotificationBanners.shared.onMarkReadAction = { [weak self] nk in
            self?.notifications.markNotifRead(notifKey: nk)
        }
        PhoneNotificationBanners.shared.onDismissAction = { [weak self] nk in
            self?.notifications.dismissNotif(notifKey: nk)
        }
        PhoneNotificationBanners.shared.onOpenAction = { [weak self] nk, pkg in
            self?.notifications.openNotifApp(notifKey: nk, pkg: pkg)
        }
        MacNowPlayingBridge.shared.configure { [weak self] cmd in
            self?.media.sendMediaCommand(cmd)
        }

        stream.mediaWatcher.onPause = { [weak self] in self?.stream.offerPausedMedia() }
        stream.mediaWatcher.onResume = { [weak self] in
            guard let self else { return }
            self.stream.cancelAutoStreamOffer(matching: self.media.lastMediaInfo)
        }
        if settings.isAutoVideoHandoverEnabled {
            stream.mediaWatcher.start()
            stream.pendingAutoOfferCheck = true
        }
        media.mediaRemoteSource.onInfo = { [weak self] info in self?.media.handleMediaRemoteInfo(info) }
        media.updateMediaRemoteHelper()
    }

    private func configureStores() {
        configureSettingsStore()
        configureMediaAndShareStores()
        configureSyncAndControlStores()
        configureSecondaryStores()
    }

    private func configureSettingsStore() {
        settings.configure(dependencies: .init(
            updateCachedAdbEndpoint: { [weak self] endpoint in
                self?.cachedAdbEndpoint = endpoint
                if let url = self?.adbEndpointCacheURL {
                    AdbEndpointCache.save(endpoint, to: url)
                }
            },
            streamApplyMediaWatcherState: { [weak self] in self?.stream.applyMediaWatcherState() },
            log: { [weak self] in self?.appendLog($0) },
            isMirrorDisplayActive: { [weak self] in
                guard let self else { return false }
                return self.device.isMirrorLive && !self.device.isMirrorPocketed && self.link.isGattConnected
            },
            mirrorDisplayPower: { [weak self] on, delay in self?.device.onMirrorDisplayPower?(on, delay) },
            mediaApplyMacMediaMirrorState: { [weak self] in self?.media.applyMacMediaMirrorState() },
            mediaPhoneMirrorEnabledChanged: { [weak self] enabled in
                self?.media.phoneMirrorEnabledChanged(enabled)
            },
            mediaNowPlayingBridgeEnabledChanged: { [weak self] enabled, phoneMirror in
                self?.media.nowPlayingBridgeEnabledChanged(enabled, phoneMirrorEnabled: phoneMirror)
            },
            bleSetPasteboardNotificationEnabled: { [weak self] in
                self?.ble.setPasteboardNotificationEnabled($0)
            },
            bleSetSyncClipboardImagesEnabled: { [weak self] in self?.ble.syncClipboardImagesEnabled = $0 },
            bleWriteClipboardImageSyncEnabled: { [weak self] in self?.ble.writeClipboardImageSyncEnabled($0) },
            bleWriteScreenshotSyncEnabled: { [weak self] in self?.ble.writeScreenshotSyncEnabled($0) },
            bleSetAutoGattConnect: { [weak self] in self?.ble.autoGattConnect = $0 },
            bleDisconnectGatt: { [weak self] in self?.ble.disconnectGatt() },
            bleWriteNotifCommand: { [weak self] opcode, body in
                self?.ble.writeNotifCommand(opcode: opcode, body: body)
            },
            linkApplySmartSyncState: { [weak self] in self?.link.applySmartSyncState() },
            linkConnectGatt: { [weak self] in self?.link.connectGatt() },
            linkWantsLiveLink: { [weak self] in self?.link.wantsLiveLink ?? false },
            linkIsGattConnected: { [weak self] in self?.link.isGattConnected ?? false },
            bumpLinkPreviewEpoch: { [weak self] in self?.clipboard.linkPreviewEpoch &+= 1 },
            notificationsSyncPhoneNotifSettings: { [weak self] in self?.notifications.syncPhoneNotifSettings() },
            notificationsClearMenuBarNotifications: { [weak self] in self?.notifications.clearMenuBarNotifications() },
            flushQuietQueueIfNeeded: { inQuiet in
                PhoneNotificationBanners.shared.flushQuietQueueIfNeeded(inQuietHours: inQuiet)
            },
            spotlightSyncEnabledChanged: { [weak self] enabled in
                guard let self else { return }
                if enabled {
                    if self.link.isGattConnected {
                        SpotlightAppIndexer.shared.sync(
                            apps: self.appList.phoneInstalledApps,
                            deviceName: self.device.deviceName ?? "Android"
                        )
                        if self.appList.phoneInstalledApps.isEmpty { self.appList.syncInstalledApps() }
                    }
                } else {
                    SpotlightAppIndexer.shared.clear()
                }
            },
            applyControlServerState: { [weak self] in self?.control.applyControlServerState() },
            macShareSync: { [weak self] in self?.macShare.syncMacShare() },
            macShareSetReadOnly: { [weak self] value in self?.macShare.macShareServer?.isReadOnly = value },
            macShareRefreshGate: { [weak self] in self?.macShare.refreshMacShareGate() },
            macShareRestartIfServing: { [weak self] in self?.macShare.restartMacShareIfServing() },
            maybeAutoUpdatePhoneApp: { [weak self] in self?.onDemand.maybeAutoUpdatePhoneApp() },
            syncInstalledApps: { [weak self] in self?.appList.syncInstalledApps() },
            phoneInstalledAppsEmpty: { [weak self] in self?.appList.phoneInstalledApps.isEmpty ?? true }
        ))
    }

    private func configureMediaAndShareStores() {
        media.configure(dependencies: .init(
            isGattConnected: { [weak self] in self?.link.isGattConnected ?? false },
            isMacMediaMirrorEnabled: { [weak self] in self?.settings.isMacMediaMirrorEnabled ?? false },
            isAutoVideoHandoverEnabled: { [weak self] in self?.settings.isAutoVideoHandoverEnabled ?? false },
            lastMediaWasPlaying: { [weak self] in self?.stream.lastMediaWasPlaying ?? false },
            setLastMediaWasPlaying: { [weak self] in self?.stream.lastMediaWasPlaying = $0 },
            pendingAutoOfferCheck: { [weak self] in self?.stream.pendingAutoOfferCheck ?? false },
            setPendingAutoOfferCheck: { [weak self] in self?.stream.pendingAutoOfferCheck = $0 },
            offerPausedMedia: { [weak self] in self?.stream.offerPausedMedia() },
            cancelAutoStreamOffer: { [weak self] in self?.stream.cancelAutoStreamOffer(matching: $0) },
            writeMacMediaState: { [weak self] body in
                self?.ble.writeNotifCommand(opcode: BleProtocol.macMediaOpState, body: body)
            },
            settings: settings,
            ble: ble,
            endpoint: { [weak self] in self?.settings.endpoint },
            phoneHttpPort: { [weak self] in self?.settings.phoneHttpPort ?? 0 },
            topAppLabel: { [weak self] hash in
                self?.appList.topApps.first(where: { $0.hash == hash })?.label
            },
            bumpIconCacheEpoch: { [weak self] in self?.appList.iconCacheEpoch += 1 }
        ))
        macShare.configure(dependencies: .init(
            isGattConnected: { [weak self] in self?.link.isGattConnected ?? false },
            macShareEnabled: { [weak self] in self?.settings.macShareEnabled ?? false },
            macShareScopeRaw: { [weak self] in self?.settings.macShareScopeRaw ?? LocalMacFs.Scope.curated.rawValue },
            macShareCustomPath: { [weak self] in self?.settings.macShareCustomPath },
            macShareReadOnly: { [weak self] in self?.settings.macShareReadOnly ?? false },
            macShareRequireUnlocked: { [weak self] in self?.settings.macShareRequireUnlocked ?? false },
            macSharePort: { [weak self] in self?.macSharePort ?? 52811 },
            macShareToken: { [weak self] in self?.macShareToken ?? "" },
            isScreenLocked: { [weak self] in self?.control.screenLockedProvider() ?? false },
            sendMacShareFrame: { [weak self] body in
                self?.ble.writeNotifCommand(opcode: BleProtocol.notifOpMacShare, body: body)
            },
            log: { [weak self] in self?.appendLog($0) }
        ))
        storage.configure(dependencies: .init(
            settings: settings,
            ble: ble,
            link: link,
            device: device,
            activeFolderSyncId: { [weak self] in self?.folderSyncSession.activeFolderSyncId },
            log: { [weak self] in self?.appendLog($0) }
        ))
        transferStore.configure(dependencies: .init(
            settings: settings,
            ble: ble,
            adb: adb,
            link: { [weak self] in self?.link },
            storage: { [weak self] in self?.storage },
            device: { [weak self] in self?.device },
            log: { [weak self] in self?.appendLog($0) }
        ))
        folderSyncSession.configure(dependencies: .init(
            settings: settings,
            link: link,
            storage: storage,
            fsClient: { [weak self] in
                guard let self else { throw FsError.needsPermission }
                return try await self.transferStore.fsClient()
            },
            canonicalPhonePath: { fs, path in
                await PhoneFs.canonicalPhonePath(fs: fs, path: path)
            },
            log: { [weak self] in self?.appendLog($0) }
        ))
    }

    private func configureSyncAndControlStores() {
        onDemand.configure(dependencies: .init(
            adb: adb,
            apkPath: { [weak self] in self?.setup.apkPath },
            autoUpdatePhoneApp: { [weak self] in self?.settings.autoUpdatePhoneApp ?? false },
            isGattConnected: { [weak self] in self?.link.isGattConnected ?? false },
            wantsLiveLink: { [weak self] in self?.link.wantsLiveLink ?? false },
            forceReconnectSmartLink: { [weak self] in self?.link.forceReconnectSmartLink() },
            phoneAppVersionCode: { [weak self] in self?.device.phoneAppVersionCode },
            phoneAppBuild: { [weak self] in self?.device.phoneAppBuild },
            phonePermissions: { [weak self] in self?.device.phonePermissions ?? [:] },
            isAdbConnected: { [weak self] in self?.device.isAdbConnected ?? false },
            setAdbConnected: { [weak self] in self?.device.isAdbConnected = $0 },
            setAdbConnecting: { [weak self] in self?.device.isAdbConnecting = $0 },
            setHasStartedAdb: { [weak self] in self?.device.hasStartedAdb = $0 },
            adbPortBleTimeout: { [weak self] in self?.device.adbPortBleTimeout ?? 8 },
            endpoint: { [weak self] in self?.settings.endpoint },
            setEndpoint: { [weak self] in self?.settings.endpoint = $0 },
            ensureAdaptiveLink: { [weak self] timeout, completion in
                self?.ble.ensureAdaptiveLink(timeout: timeout, completion: completion)
            },
            reportAdbConnectionState: { [weak self] in self?.ble.reportAdbConnectionState($0) },
            requestAdbPort: { [weak self] timeout, completion in
                self?.ble.requestAdbPort(timeout: timeout, completion: completion)
            },
            syncExternalAdbConnection: { [weak self] startDaemonIfNeeded in
                await self?.device.syncExternalAdbConnection(startDaemonIfNeeded: startDaemonIfNeeded) ?? false
            },
            closeAdbSession: { [weak self] ep, waitSeconds, logPrefix in
                await self?.device.closeAdbSession(ep, waitForGattSeconds: waitSeconds, logPrefix: logPrefix)
            },
            log: { [weak self] in self?.appendLog($0) }
        ))
        control.configure(dependencies: .init(
            settings: settings,
            ble: ble,
            link: { [weak self] in self?.link },
            device: { [weak self] in self?.device },
            storage: { [weak self] in self?.storage },
            transfer: { [weak self] in self?.transferStore },
            onDemand: { [weak self] in self?.onDemand },
            notifications: { [weak self] in self?.notifications },
            media: { [weak self] in self?.media },
            stream: { [weak self] in self?.stream },
            caffeinate: { [weak self] in self?.caffeinate },
            events: { [weak self] in self?.events },
            setup: { [weak self] in self?.setup },
            folderSyncSession: { [weak self] in self?.folderSyncSession },
            log: { [weak self] in self?.appendLog($0) }
        ))
        events.sendConfig = { [weak self] body in
            self?.ble.writeNotifCommand(opcode: 0x06, body: body)
        }
        events.sendEventFrame = { [weak self] body in
            self?.ble.writeNotifCommand(opcode: BleProtocol.eventOpSend, body: body)
        }
        events.isBleConnected = { [weak self] in
            self?.link.isGattConnected ?? false
        }
        events.runBuiltinAction = { [weak self] action, ttl in
            Task { @MainActor [weak self] in
                self?.control.runBuiltinEventAction(action, ttlSeconds: ttl)
            }
        }
        events.runExec = { argv, extraEnv in
            EventStore.defaultExecRunner(argv: argv, extraEnv: extraEnv)
        }
        events.log = { [weak self] in self?.appendLog($0) }
    }

    private func configureSecondaryStores() {
        notifications.configure(dependencies: .init(
            settings: settings,
            ble: ble,
            link: link,
            media: media,
            appList: { [weak self] in self?.appList },
            clipboard: { [weak self] in self?.clipboard },
            clipStore: { [weak self] in self?.clipStore },
            log: { [weak self] in self?.appendLog($0) },
            fetchImagePort: { [weak self] in await self?.clipboard.requestImagePort() },
            publishClipboardState: { [weak self] in self?.clipboard.publishClipboardState() },
            openMirrorForNotification: { [weak self] target in
                self?.device.mirrorWindowRequest?(MirrorWindowRequest(open: true, targetPackage: target))
            },
            isNotifForwardEnabled: { [weak self] in self?.settings.isNotifForwardEnabled ?? false },
            isScreenGateEnabled: { [weak self] in self?.settings.isScreenGateEnabled ?? false },
            isDndSyncEnabled: { [weak self] in self?.settings.isDndSyncEnabled ?? false },
            isTopAppsNotifEnabled: { [weak self] in self?.appList.isTopAppsNotifEnabled ?? false },
            topAppLimit: { [weak self] in self?.appList.topAppLimit ?? 5 },
            clipRetentionHours: { [weak self] in self?.clipboard.clipRetentionHours ?? ClipConstants.defaultRetentionHours },
            isAutoCopySharedImageEnabled: { [weak self] in self?.settings.isAutoCopySharedImageEnabled ?? false },
            isBleHighTxPowerEnabled: { [weak self] in self?.settings.isBleHighTxPowerEnabled ?? false },
            writeNotifCommand: { [weak self] opcode, body in
                self?.ble.writeNotifCommand(opcode: opcode, body: body)
            }
        ))
        appList.configure(dependencies: .init(
            settings: settings,
            defaults: defaults,
            ble: ble,
            link: link,
            device: device,
            log: { [weak self] in self?.appendLog($0) },
            fetchImagePort: { [weak self] in await self?.clipboard.requestImagePort() },
            syncPhoneNotifSettings: { [weak self] in self?.notifications.syncPhoneNotifSettings() },
            phoneForegroundApp: { [weak self] in self?.notifications.phoneForegroundApp },
            phonePreviousApp: { [weak self] in self?.notifications.phonePreviousApp },
            notifications: { [weak self] in self?.notifications }
        ))
        clipboard.configure(dependencies: .init(
            settings: settings,
            ble: ble,
            link: link,
            device: device,
            deviceSwitch: deviceSwitch,
            macShare: macShare,
            clipStore: clipStore,
            notifications: { [weak self] in self?.notifications },
            markLocalPasteboardChange: { [weak self] in self?.ble.markLocalPasteboardChange() },
            log: { [weak self] in self?.appendLog($0) },
            prefetchLinkPreviewIfNeeded: { [weak self] text in
                self?.link.prefetchLinkPreviewIfNeeded(for: text)
            },
            notifyClipNotification: { [weak self] text, source in
                self?.notifications.notifyClipNotification(text, source: source)
            },
            flushHeldAdbConnect: { [weak self] in self?.device.flushHeldAdbConnect() }
        ))
        device.configure(dependencies: .init(
            settings: settings,
            adb: adb,
            ble: ble,
            setup: setup,
            defaults: defaults,
            endpoint: { [weak self] in self?.settings.endpoint },
            setEndpoint: { [weak self] in self?.settings.endpoint = $0 },
            cachedAdbEndpoint: { [weak self] in self?.cachedAdbEndpoint },
            setCachedAdbEndpoint: { [weak self] in self?.cachedAdbEndpoint = $0 },
            link: { [weak self] in self?.link },
            appList: { [weak self] in self?.appList },
            notifications: { [weak self] in self?.notifications },
            clipboard: { [weak self] in self?.clipboard },
            onDemand: { [weak self] in self?.onDemand },
            deviceSwitch: { [weak self] in self?.deviceSwitch },
            requestAdbPort: { [weak self] completion in self?.ble.requestAdbPort(completion: completion) },
            isPhoneScreenOn: { [weak self] in self?.notifications.isPhoneScreenOn ?? false },
            isGattConnected: { [weak self] in self?.link.isGattConnected ?? false },
            retryAfterReconnect: { [weak self] action in self?.link.retryAfterReconnect(action) }
        ))
    }

}
