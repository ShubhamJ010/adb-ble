extension AppModel {
    func configureCallbacks() {
        ble.syncClipboardImagesEnabled = isSyncClipboardImagesEnabled
        ble.setNotifForwarding(isNotifForwardEnabled)

        ble.onEndpoint = { [weak self] endpoint, rssi, name in
            self?.handleReply(endpoint, rssi: rssi, name: name)
        }
        ble.onTimeout = { [weak self] in
            self?.link.handleTimeout()
        }
        ble.onStateChange = { [weak self] state in
            self?.link.handleBluetoothStateChange(state)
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
            guard text != self.clipboard.lastNotifiedClip else { return }
            self.clipboard.lastNotifiedClip = text
            self.notifyClipNotification(text, source: "Mac")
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
            self?.recordLocalMacText(text)
        }
        ble.onAutoWriteFailed = { [weak self] text, err in
            self?.handleAutoWriteFailed(text: text, error: err)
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
                self.setup.updateFriendlyName(btName, forIP: self.endpoint?.ip)
            }
            self.handleGattStatus(connected)
        }
        ble.onLinkLost = { [weak self] in
            self?.link.handleLinkLost()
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
                self.stream.stopStream(sendCancel: false)
            } else {
                self.stream.markStreamOpened()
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
    }



    private func configureNotificationAndMediaCallbacks() {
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

        stream.mediaWatcher.onPause = { [weak self] in self?.stream.offerPausedMedia() }
        stream.mediaWatcher.onResume = { [weak self] in
            guard let self else { return }
            self.stream.cancelAutoStreamOffer(matching: self.media.lastMediaInfo)
        }
        if isAutoVideoHandoverEnabled {
            stream.mediaWatcher.start()
            stream.pendingAutoOfferCheck = true
        }
        media.mediaRemoteSource.onInfo = { [weak self] info in self?.handleMediaRemoteInfo(info) }
        updateMediaRemoteHelper()
    }

}
