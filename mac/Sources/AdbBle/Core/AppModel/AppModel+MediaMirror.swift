import Foundation

extension AppModel {

    // MARK: - Mac -> Android media mirror (inverse of MacNowPlayingBridge)

    func applyMacMediaMirrorState() {
        updateMediaRemoteHelper()
        if !isMacMediaMirrorEnabled {
            sendMacMediaClear()
            macMediaState = nil
            macMediaKey = nil
        } else {
            // Send current playback now, not at the next track change.
            mediaRemoteSource.refresh()
        }
    }

    /// Helper serves both the mirror and (auto-handover) pause detection +
    /// web-link resume offsets; runs while either feature is on.
    func updateMediaRemoteHelper() {
        if isMacMediaMirrorEnabled || isAutoVideoHandoverEnabled {
            mediaRemoteSource.start()
        } else {
            mediaRemoteSource.stop()
        }
    }

    /// Single entry for helper emits: stash for pos matching, mirror to the
    /// phone when enabled, and drive auto handover on play/pause edges
    /// (exact, unlike the CoreAudio proxy which other audio can mask).
    func handleMediaRemoteInfo(_ info: MediaRemoteSource.Info?) {
        let wasPlaying = lastMediaInfo?.playing ?? false
        lastMediaInfo = info
        if isMacMediaMirrorEnabled {
            handleMacMediaInfo(info)
        }
        guard isAutoVideoHandoverEnabled else { return }
        if info?.playing == true {
            cancelAutoStreamOffer()
        } else if wasPlaying, info?.playing == false {
            offerPausedMedia()
        }
    }

    /// Video-call apps: never mirror, never show stream button for these.
    /// (URL-side guard for browser tabs is LocalMediaWatcher.isCallSite.)
    static func isCallTitle(_ title: String) -> Bool {
        let t = title.lowercased()
        return t.hasPrefix("meet -") || t.hasPrefix("google meet") || t.hasPrefix("zoom")
            || t.contains("microsoft teams") || t.hasPrefix("webex") || t.hasPrefix("jitsi meet")
    }

    func handleMacMediaInfo(_ info: MediaRemoteSource.Info?) {
        guard isMacMediaMirrorEnabled else { return }
        guard let info, !Self.isCallTitle(info.title) else {
            sendMacMediaClear()
            macMediaState = nil
            macMediaKey = nil
            return
        }
        // Loop guard: our own bridge mirrors phone media into Mac Now Playing;
        // MediaRemote would read it straight back and echo it to the phone.
        if let phone = mediaState, phone.track == info.title, phone.artist == info.artist {
            return
        }
        let key = "\(info.title)|\(info.artist)|\(info.playing)|\(info.posSec)|\(info.durSec)"
        let state = PhoneMediaState(
            appHash: 0, pkg: "mac", track: info.title, artist: info.artist,
            playing: info.playing, posSec: info.posSec, durSec: info.durSec)
        macMediaState = state
        // posSec is extrapolated to send time above; seeks ride BLE via the
        // key. Helper emits on change events only, so no polling flood.
        guard key != macMediaKey else { return }
        guard isGattConnected else { return }
        macMediaKey = key
        ble.writeNotifCommand(opcode: BleProtocol.macMediaOpState, body: [
            "track": info.title, "artist": info.artist, "playing": info.playing,
            "pos": info.posSec, "dur": info.durSec
        ])
    }

    func macMediaCommand(_ cmd: String) {
        guard isMacMediaMirrorEnabled else { return }
        // Toggle arrives as play/pause from the phone (it knows current state).
        mediaRemoteSource.send(cmd)
    }

    private func sendMacMediaClear() {
        guard macMediaState != nil, isGattConnected else { return }
        ble.writeNotifCommand(opcode: BleProtocol.macMediaOpState, body: ["clear": true])
    }
}
