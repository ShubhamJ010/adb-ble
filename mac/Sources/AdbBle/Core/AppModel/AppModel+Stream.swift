import Foundation

extension AppModel {

    // MARK: - Mac -> Android video stream handover

    func applyMediaWatcherState() {
        if isAutoVideoHandoverEnabled {
            mediaWatcher.start()
            updateMediaRemoteHelper()
            // Already paused: arm a one-shot check for the helper's first
            // emit. Checking lastMediaInfo here misses when the helper was
            // stopped (nil) until it answers.
            pendingAutoOfferCheck = true
            mediaRemoteSource.refresh()
            return
        } else {
            mediaWatcher.stop()
            // Turning auto off withdraws an untapped auto offer today, not at TTL.
            if streamAuto, !streamOpened { stopStream(sendCancel: true) }
        }
        updateMediaRemoteHelper()
    }

    /// True when the active Now Playing client is a known local video player
    /// (not a browser). Gates the Device tab stream button.
    var isLocalMediaPlaying: Bool {
        guard let info = lastMediaInfo else { return false }
        return LocalMediaWatcher.isLocalPlayerBundleID(info.bundleID)
    }

    /// Manual entry: local player video file only. Browser video links are
    /// handled by the copied-link notification flow instead.
    func streamCurrentVideo(posSec: Int = 0) {
        mediaRemoteSource.fetchOnce { [weak self] _ in
            guard let self else { return }
            self.offerFromPlayer(auto: false, posSec: posSec, logMissing: true)
            self.updateMediaRemoteHelper()
        }
    }

    /// Auto entry (playback paused): local player video file only.
    func offerPausedMedia() {
        guard isAutoVideoHandoverEnabled, !streamOpened else { return }
        if activeStreamName != nil, streamAuto { return }
        if let info = lastMediaInfo, LocalMediaWatcher.isBrowserBundleID(info.bundleID) { return }
        if lastMediaInfo == nil {
            mediaRemoteSource.fetchOnce { [weak self] info in
                guard let self else { return }
                // nil = no MR origin (local player): offer anyway, pos stays 0.
                if info != nil { self.offerPausedMedia() } else { self.offerFromPlayer(auto: true, posSec: 0, logMissing: false) }
            }
            return
        }
        offerFromPlayer(auto: true, posSec: 0, logMissing: false)
    }

    /// Auto offers recheck at landing: the scan is async, and resume,
    /// toggle-off, or a manual offer in between must win over a stale scan.
    private func autoOfferStillValid() -> Bool {
        guard isAutoVideoHandoverEnabled, !streamOpened else { return false }
        if activeStreamName != nil, !streamAuto { return false }
        return lastMediaInfo?.playing != true
    }

    private func offerFromPlayer(auto: Bool, posSec: Int, logMissing: Bool) {
        guard !offerInFlight else { return }
        offerInFlight = true
        mediaWatcher.currentVideoFile { [weak self] file in
            guard let self else { return }
            self.offerInFlight = false
            guard let file else {
                if logMissing { self.appendLog("stream · no local video file playing") }
                return
            }
            if auto, !self.autoOfferStillValid() { return }
            self.startStream(fileURL: file, posSec: posSec, auto: auto)
        }
    }

    /// Checks a copied URL against the active browser Now Playing tab.
    /// - YouTube watch/youtu.be: stamps `?t=Ns` onto the outgoing clipboard text.
    /// - Other sites (e.g. cinejoy.pk): leaves clipboard text clean and returns
    ///   `linkHint` so the existing 0x18 link notification displays `Start from m:ss`.
    /// - Non-matching links (Twitter, Reddit, other videos): untouched.
    func stampCopiedLinkIfPlaying(_ text: String, completion: @escaping (String, (url: URL, title: String, posSec: Int)?) -> Void) {
        guard streamSendResumePos,
              let copiedURL = text.singleLinkURL,
              let playing = lastMediaInfo,
              playing.posSec > 5,
              LocalMediaWatcher.isBrowserBundleID(playing.bundleID) else {
            completion(text, nil)
            return
        }
        let posSec = playing.posSec
        mediaWatcher.currentBrowserMedia(videoOnly: false, preferredTitle: playing.title, preferredArtist: playing.artist) { media in
            guard let media, LocalMediaWatcher.urlsMatchIgnoringTime(copiedURL, media.url) else {
                completion(text, nil)
                return
            }
            if Self.isTimestampableWebURL(copiedURL) {
                let stamped = Self.timestampedURL(copiedURL, posSec: posSec)
                completion(stamped.absoluteString, nil)
            } else {
                completion(text, (copiedURL, media.title, posSec))
            }
        }
    }

    /// Web-page variant of the stream offer: no LAN server, phone opens the
    /// URL itself (native app / browser). Reuses 0x18 with mime=text/html;
    /// 0x19 resume-cancel and the 2-min idle TTL apply unchanged.
    @discardableResult
    func startWebLink(url: URL, title: String, posSec: Int, auto: Bool) -> Bool {
        guard isGattConnected else {
            appendLog("stream · phone BLE not connected")
            return false
        }
        var base = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let baseItems = base?.queryItems?.filter { $0.name != "t" }
        base?.queryItems = baseItems
        let baseKey = base?.url?.absoluteString ?? url.absoluteString
        // 15s not 60s: a deliberate re-pause after checking the phone must
        // re-offer; 15s still eats spacebar-bounce double edges.
        if auto, lastWebOfferURL == baseKey, Date().timeIntervalSince(lastWebOfferAt) < 15 {
            appendLog("stream · web offer cooldown · \(title)")
            return false
        }
        // Resume offset: explicit pos wins, else mirror agrees this tab is what's playing.
        var effectivePos = posSec
        if effectivePos <= 0, let playing = lastMediaInfo, playing.posSec > 5,
           LocalMediaWatcher.matchesPreferred(tabTitle: title, title: playing.title, artist: playing.artist) {
            effectivePos = playing.posSec
        }
        var target = url
        if effectivePos > 5, Self.isTimestampableWebURL(url) {
            target = Self.timestampedURL(url, posSec: effectivePos)
        }
        streamServer?.stop()
        ble.writeNotifCommand(opcode: BleProtocol.streamOpOffer, body: [
            "url": target.absoluteString, "title": String(title.prefix(60)),
            "pos": max(0, effectivePos), "mime": "text/html"
        ])
        lastWebOfferURL = baseKey
        lastWebOfferAt = Date()
        finishOffer(name: title, auto: auto, isLocal: false)
        appendLog("stream · offered web \(title) pos=\(effectivePos) \(auto ? "(auto)" : "")")
        return true
    }

    /// YouTube watch pages only — ?t= is meaningless on Shorts loops.
    static func isTimestampableWebURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        if host == "youtu.be" { return true }
        return host.contains("youtube.com") && url.path.hasPrefix("/watch")
    }

    /// Replaces any stale `t=` query param with `posSec` seconds.
    static func timestampedURL(_ url: URL, posSec: Int) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        comps.queryItems = (comps.queryItems ?? []).filter { $0.name != "t" }
            + [URLQueryItem(name: "t", value: "\(posSec)s")]
        return comps.url ?? url
    }

    /// True only while a local-file LAN stream is up. Web-link offers run
    /// no Mac server, so the Device tab shows Stop only for this state.
    var isLocalStreamActive: Bool {
        activeStreamName != nil && activeStreamIsLocal
    }

    /// Offer bookkeeping: resume-cancel and the 2-min untapped TTL;
    /// phone ack sets streamOpened.
    private func finishOffer(name: String, auto: Bool, isLocal: Bool) {
        streamAuto = auto
        streamOpened = false
        activeStreamIsLocal = isLocal
        activeStreamName = name
        armStreamIdle(touched: false)
    }

    /// Phone opened the offered content: Mac resume must no longer cancel it.
    func markStreamOpened() {
        guard activeStreamName != nil else { return }
        streamOpened = true
        armStreamIdle(touched: true)
    }

    @discardableResult
    func startStream(fileURL: URL, posSec: Int, auto: Bool) -> Bool {
        guard isGattConnected else {
            appendLog("stream · phone BLE not connected")
            return false
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            appendLog("stream · missing \(fileURL.lastPathComponent)")
            return false
        }
        let server = streamServer ?? MacStreamServer()
        streamServer = server
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        server.onFirstStream = { [weak self] in
            DispatchQueue.main.async {
                // Every GET is use: re-arm so a long film stays up while the
                // phone keeps fetching; idle-off fires 5 min after last GET.
                guard let self else { return }
                self.streamOpened = true
                self.armStreamIdle(touched: true)
            }
        }
        do {
            try server.start(file: fileURL, token: token)
        } catch {
            appendLog("stream · \(error.localizedDescription)")
            return false
        }
        guard let url = server.urlString else {
            appendLog("stream · no LAN URL")
            server.stop()
            return false
        }
        let mime = MacStreamServer.mime(for: fileURL.path)
        let fileName = fileURL.lastPathComponent
        let title = String(fileName.prefix(60))
        // Resume offset: explicit pos wins, else mirror's current position
        // when it agrees this file is what's playing (web path parity).
        var effectivePos = posSec
        if effectivePos <= 0, streamSendResumePos, let playing = lastMediaInfo, playing.posSec > 5 {
            let stem = fileURL.deletingPathExtension().lastPathComponent
            if LocalMediaWatcher.titlesMatch(playing.title, fileName) || LocalMediaWatcher.titlesMatch(playing.title, stem) {
                effectivePos = playing.posSec
            }
        }
        ble.writeNotifCommand(opcode: BleProtocol.streamOpOffer, body: [
            "url": url, "title": title, "pos": max(0, effectivePos), "mime": mime
        ])
        finishOffer(name: fileName, auto: auto, isLocal: true)
        appendLog("stream · offered \(title) pos=\(effectivePos) \(auto ? "(auto)" : "")")
        return true
    }

    func stopStream(sendCancel: Bool = true) {
        streamIdleWork?.cancel()
        streamIdleWork = nil
        guard activeStreamName != nil || streamServer != nil else { return }
        streamServer?.stop()
        if sendCancel, isGattConnected {
            ble.writeNotifCommand(opcode: BleProtocol.streamOpCancel)
        }
        activeStreamName = nil
        activeStreamIsLocal = false
        streamAuto = false
        streamOpened = false
    }

    /// Mac resumed playback: drop an untapped auto offer (phone banner too).
    /// `matching` gates out other-source resumes (a second browser/tab or a
    /// system sound must not kill this offer); nil = unconditional. Full
    /// Info, not just title: MR splits series into artist, episode into
    /// title, and the offered tab name carries the series.
    func cancelAutoStreamOffer(matching: MediaRemoteSource.Info? = nil) {
        guard streamCancelOnResume, streamAuto, !streamOpened, activeStreamName != nil else { return }
        if let matching, let name = activeStreamName,
           !LocalMediaWatcher.matchesPreferred(tabTitle: name, title: matching.title, artist: matching.artist) { return }
        appendLog("stream · auto offer cancelled (Mac resumed)")
        stopStream(sendCancel: true)
    }

    private func armStreamIdle(touched: Bool) {
        streamIdleWork?.cancel()
        // Untapped offer dies after streamOfferTTLMinutes; active stream dies
        // streamIdleMinutes after its last GET (re-armed per GET).
        let minutes = touched ? streamIdleMinutes : streamOfferTTLMinutes
        let delay: TimeInterval = TimeInterval(max(1, minutes) * 60)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.appendLog(touched ? "stream · stopped after idle" : "stream · idle offer expired")
            self.stopStream(sendCancel: true)
        }
        streamIdleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
