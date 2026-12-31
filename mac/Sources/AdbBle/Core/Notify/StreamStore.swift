import AppKit
import Foundation
import IOKit.pwr_mgt
import Observation

/// Mac -> Android video stream handover.
@Observable
final class StreamStore {
    struct Dependencies {
        let isGattConnected: () -> Bool
        let isAutoVideoHandoverEnabled: () -> Bool
        let streamSendResumePos: () -> Bool
        let streamCancelOnResume: () -> Bool
        let streamOfferTTLMinutes: () -> Int
        let streamIdleMinutes: () -> Int
        let streamHoldSleep: () -> Bool
        let lastMediaInfo: () -> MediaRemoteSource.Info?
        let fetchMediaInfoOnce: (@escaping (MediaRemoteSource.Info?) -> Void) -> Void
        let refreshMediaRemote: () -> Void
        let updateMediaRemoteHelper: () -> Void
        let writeCommand: (UInt8, [String: Any]?) -> Void
        let log: (String) -> Void
    }

    var activeStreamName: String?
    var activeStreamIsLocal = false
    @ObservationIgnored var streamServer: MacStreamServer?
    @ObservationIgnored let mediaWatcher = LocalMediaWatcher()
    @ObservationIgnored var streamAuto = false
    @ObservationIgnored var streamOpened = false
    @ObservationIgnored var lastWebOfferURL: String?
    @ObservationIgnored var lastWebOfferAt = Date.distantPast
    @ObservationIgnored var streamIdleWork: DispatchWorkItem?
    @ObservationIgnored var offerInFlight = false
    @ObservationIgnored var pendingAutoOfferCheck = false
    @ObservationIgnored var lastMediaWasPlaying = false
    /// Hard wall-clock cap so a stuck/polling client can never prevent sleep forever.
    static let maxSleepHoldSeconds: TimeInterval = 4 * 3600
    @ObservationIgnored var sleepAssertionID: IOPMAssertionID = 0
    @ObservationIgnored var sleepCapWork: DispatchWorkItem?
    @ObservationIgnored var sleepAssertionProvider: () -> IOPMAssertionID? = StreamStore.defaultSleepAssertion
    @ObservationIgnored var sleepAssertionReleaser: (IOPMAssertionID) -> Void = { IOPMAssertionRelease($0) }
    @ObservationIgnored private let dependencies: Dependencies

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    deinit {
        releaseSleepAssertion(reason: nil)
    }

    private static func defaultSleepAssertion() -> IOPMAssertionID? {
        var id: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "AdbBle active video stream" as CFString,
            &id
        )
        return status == kIOReturnSuccess ? id : nil
    }

    func syncSleepAssertion() {
        if dependencies.streamHoldSleep(), isLocalStreamActive {
            acquireSleepAssertionIfNeeded()
        } else {
            releaseSleepAssertion(reason: "stream inactive or toggle off")
        }
    }

    private func acquireSleepAssertionIfNeeded() {
        guard sleepAssertionID == 0 else { return }
        guard let id = sleepAssertionProvider() else {
            dependencies.log("stream · sleep assertion failed")
            return
        }
        sleepAssertionID = id
        sleepCapWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.releaseSleepAssertion(reason: "4h hard cap")
        }
        sleepCapWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxSleepHoldSeconds, execute: work)
        dependencies.log("stream · holding system sleep (4h max)")
    }

    func releaseSleepAssertion(reason: String?) {
        let wasHeld = sleepAssertionID != 0 || sleepCapWork != nil
        sleepCapWork?.cancel()
        sleepCapWork = nil
        if sleepAssertionID != 0 {
            sleepAssertionReleaser(sleepAssertionID)
            sleepAssertionID = 0
        }
        if wasHeld, let reason {
            dependencies.log("stream · sleep hold released (\(reason))")
        }
    }

    func applyMediaWatcherState() {
        syncSleepAssertion()
        if dependencies.isAutoVideoHandoverEnabled() {
            mediaWatcher.start()
            dependencies.updateMediaRemoteHelper()
            // Already paused: arm a one-shot check for the helper's first
            // emit. Checking lastMediaInfo here misses when the helper was
            // stopped (nil) until it answers.
            pendingAutoOfferCheck = true
            dependencies.refreshMediaRemote()
            return
        } else {
            mediaWatcher.stop()
            // Turning auto off withdraws an untapped auto offer today, not at TTL.
            if streamAuto, !streamOpened { stopStream(sendCancel: true) }
        }
        dependencies.updateMediaRemoteHelper()
    }

    /// True when the active Now Playing client is a known local video player
    /// (not a browser). Gates the Device tab stream button.
    var isLocalMediaPlaying: Bool {
        guard let info = dependencies.lastMediaInfo() else { return false }
        return LocalMediaWatcher.isLocalPlayerBundleID(info.bundleID)
    }

    /// Manual entry: local player video file only. Browser video links are
    /// handled by the copied-link notification flow instead.
    func streamCurrentVideo(posSec: Int = 0) {
        dependencies.fetchMediaInfoOnce { [weak self] _ in
            guard let self else { return }
            self.offerFromPlayer(auto: false, posSec: posSec, logMissing: true)
            self.dependencies.updateMediaRemoteHelper()
        }
    }

    /// Auto entry (playback paused): local player video file only.
    func offerPausedMedia() {
        guard dependencies.isAutoVideoHandoverEnabled(), !streamOpened else { return }
        if activeStreamName != nil, streamAuto { return }
        if let info = dependencies.lastMediaInfo(), LocalMediaWatcher.isBrowserBundleID(info.bundleID) { return }
        if dependencies.lastMediaInfo() == nil {
            dependencies.fetchMediaInfoOnce { [weak self] info in
                guard let self else { return }
                // nil = no MR origin (local player): offer anyway, pos stays 0.
                if info != nil {
                    self.offerPausedMedia()
                } else {
                    self.offerFromPlayer(auto: true, posSec: 0, logMissing: false)
                }
            }
            return
        }
        offerFromPlayer(auto: true, posSec: 0, logMissing: false)
    }

    /// Auto offers recheck at landing: the scan is async, and resume,
    /// toggle-off, or a manual offer in between must win over a stale scan.
    private func autoOfferStillValid() -> Bool {
        guard dependencies.isAutoVideoHandoverEnabled(), !streamOpened else { return false }
        if activeStreamName != nil, !streamAuto { return false }
        return dependencies.lastMediaInfo()?.playing != true
    }

    private func offerFromPlayer(auto: Bool, posSec: Int, logMissing: Bool) {
        guard !offerInFlight else { return }
        offerInFlight = true
        mediaWatcher.currentVideoFile { [weak self] file in
            guard let self else { return }
            self.offerInFlight = false
            guard let file else {
                if logMissing { self.dependencies.log("stream · no local video file playing") }
                return
            }
            if auto, !self.autoOfferStillValid() { return }
            self.startStream(fileURL: file, posSec: posSec, auto: auto)
        }
    }

    /// Attaches active browser MediaRemote playback metadata to a copied URL
    /// as a 0x18 hint (no AppleScript — works on Safari, Chromium, and Gecko).
    /// Android verifies `preview.title` against `playing.title` before showing
    /// "Resume m:ss" / "Open · m:ss" or adding YouTube `?t=Ns` to the tap intent.
    func stampCopiedLinkIfPlaying(_ text: String, completion: @escaping (String, (url: URL, title: String, posSec: Int)?) -> Void) {
        guard dependencies.streamSendResumePos(),
              let copiedURL = text.singleLinkURL,
              !LocalMediaWatcher.isCallSite(copiedURL),
              let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              LocalMediaWatcher.isBrowserBundleID(frontmost) else {
            completion(text, nil)
            return
        }
        let finish: (MediaRemoteSource.Info?) -> Void = { playing in
            guard let playing else {
                completion(text, nil)
                return
            }
            let posSec = playing.currentPosSec()
            guard posSec > 5,
                  !playing.title.isEmpty,
                  LocalMediaWatcher.isBrowserBundleID(playing.bundleID),
                  frontmost == playing.bundleID else {
                completion(text, nil)
                return
            }
            completion(text, (copiedURL, playing.title, posSec))
        }
        if let cached = dependencies.lastMediaInfo(), cached.bundleID == frontmost {
            finish(cached)
        } else {
            dependencies.fetchMediaInfoOnce(finish)
        }
    }

    /// Web-page variant of the stream offer: no LAN server, phone opens the
    /// URL itself (native app / browser). Reuses 0x18 with mime=text/html;
    /// Android cancels STREAM_ID and updates LINK_ID directly with "Resume m:ss" / "Open · m:ss".
    /// Mac still tracks cooldown / `streamOfferTTLMinutes` locally.
    @discardableResult
    func startWebLink(url: URL, title: String, posSec: Int, auto: Bool) -> Bool {
        guard dependencies.isGattConnected() else {
            dependencies.log("stream · phone BLE not connected")
            return false
        }
        var base = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let baseItems = base?.queryItems?.filter { $0.name != "t" }
        base?.queryItems = baseItems
        let baseKey = base?.url?.absoluteString ?? url.absoluteString
        // 15s not 60s: a deliberate re-pause after checking the phone must
        // re-offer; 15s still eats spacebar-bounce double edges.
        if auto, lastWebOfferURL == baseKey, Date().timeIntervalSince(lastWebOfferAt) < 15 {
            dependencies.log("stream · web offer cooldown · \(title)")
            return false
        }
        // Resume offset: explicit pos wins, else mirror agrees this tab is what's playing.
        var effectivePos = posSec
        if effectivePos <= 0, dependencies.streamSendResumePos(),
           let playing = dependencies.lastMediaInfo(),
           case let livePos = playing.currentPosSec(), livePos > 5,
           LocalMediaWatcher.matchesPreferred(tabTitle: title, title: playing.title, artist: playing.artist) {
            effectivePos = livePos
        }
        var target = url
        if effectivePos > 5, Self.isTimestampableWebURL(url) {
            target = Self.timestampedURL(url, posSec: effectivePos)
        }
        streamServer?.stop()
        dependencies.writeCommand(BleProtocol.streamOpOffer, [
            "url": target.absoluteString, "title": String(title.prefix(60)),
            "pos": max(0, effectivePos), "mime": "text/html"
        ])
        lastWebOfferURL = baseKey
        lastWebOfferAt = Date()
        finishOffer(name: title, auto: auto, isLocal: false)
        dependencies.log("stream · offered web \(title) pos=\(effectivePos) \(auto ? "(auto)" : "")")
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
        guard dependencies.isGattConnected() else {
            dependencies.log("stream · phone BLE not connected")
            return false
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            dependencies.log("stream · missing \(fileURL.lastPathComponent)")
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
            dependencies.log("stream · \(error.localizedDescription)")
            return false
        }
        guard let url = server.urlString else {
            dependencies.log("stream · no LAN URL")
            server.stop()
            return false
        }
        let mime = MacStreamServer.mime(for: fileURL.path)
        let fileName = fileURL.lastPathComponent
        let title = String(fileName.prefix(60))
        // Resume offset: explicit pos wins, else mirror's current position
        // when it agrees this file is what's playing (web path parity).
        var effectivePos = posSec
        if effectivePos <= 0, dependencies.streamSendResumePos(),
           let playing = dependencies.lastMediaInfo(),
           case let livePos = playing.currentPosSec(), livePos > 5 {
            let stem = fileURL.deletingPathExtension().lastPathComponent
            if LocalMediaWatcher.titlesMatch(playing.title, fileName) || LocalMediaWatcher.titlesMatch(playing.title, stem) {
                effectivePos = livePos
            }
        }
        dependencies.writeCommand(BleProtocol.streamOpOffer, [
            "url": url, "title": title, "pos": max(0, effectivePos), "mime": mime
        ])
        finishOffer(name: fileName, auto: auto, isLocal: true)
        syncSleepAssertion()
        dependencies.log("stream · offered \(title) pos=\(effectivePos) \(auto ? "(auto)" : "")")
        return true
    }

    func stopStream(sendCancel: Bool = true) {
        streamIdleWork?.cancel()
        streamIdleWork = nil
        releaseSleepAssertion(reason: "stream stopped")
        guard activeStreamName != nil || streamServer != nil else { return }
        streamServer?.stop()
        if sendCancel, dependencies.isGattConnected() {
            dependencies.writeCommand(BleProtocol.streamOpCancel, nil)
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
        guard dependencies.streamCancelOnResume(), streamAuto, !streamOpened, activeStreamName != nil else { return }
        if let matching, let name = activeStreamName,
           !LocalMediaWatcher.matchesPreferred(tabTitle: name, title: matching.title, artist: matching.artist) { return }
        dependencies.log("stream · auto offer cancelled (Mac resumed)")
        stopStream(sendCancel: true)
    }

    private func armStreamIdle(touched: Bool) {
        streamIdleWork?.cancel()
        // Untapped offer dies after streamOfferTTLMinutes; active stream dies
        // streamIdleMinutes after its last GET (re-armed per GET).
        let minutes = touched ? dependencies.streamIdleMinutes() : dependencies.streamOfferTTLMinutes()
        let delay: TimeInterval = TimeInterval(max(1, minutes) * 60)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.dependencies.log(touched ? "stream · stopped after idle" : "stream · idle offer expired")
            self.stopStream(sendCancel: true)
        }
        streamIdleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
