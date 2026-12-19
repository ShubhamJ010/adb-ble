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

    /// Helper always runs while BLE is live so `lastMediaInfo` is fresh:
    /// the Device tab stream icon appears automatically when Mac media
    /// (local/browser) exists, with both toggles off. Detection only —
    /// auto-offer stays gated on `isAutoVideoHandoverEnabled`, mirroring
    /// on `isMacMediaMirrorEnabled`; sending stays a manual tap.
    /// Disconnected, emits go nowhere (57 MB interpreter held for nothing);
    /// reconnect restarts it via handleGattStatus.
    func updateMediaRemoteHelper() {
        if isGattConnected {
            mediaRemoteSource.start()
        } else {
            mediaRemoteSource.stop()
        }
    }

    /// True when Now Playing info is our own bridge echo: phone media mirrored
    /// into Mac `MPNowPlayingInfoCenter`, read straight back by MediaRemote.
    static func isPhoneMediaEcho(_ info: MediaRemoteSource.Info, phone: PhoneMediaState?) -> Bool {
        guard let phone else { return false }
        return phone.track == info.title && phone.artist == info.artist
    }

    /// Single entry for helper emits: stash for pos matching, mirror to the
    /// phone when enabled, and drive auto handover on play/pause edges
    /// (exact, unlike the CoreAudio proxy which other audio can mask).
    func handleMediaRemoteInfo(_ info: MediaRemoteSource.Info?) {
        let wasPlaying = lastMediaWasPlaying
        // Gate bridge echo before stash/handover: phone media must neither
        // drive auto offers nor supply a resume position for them.
        let gated: MediaRemoteSource.Info? = info.flatMap {
            Self.isPhoneMediaEcho($0, phone: mediaState) ? nil : $0
        }
        lastMediaInfo = gated
        if let gated { lastMediaWasPlaying = gated.playing }
        if isMacMediaMirrorEnabled {
            handleMacMediaInfo(gated)
        }
        guard isAutoVideoHandoverEnabled else { return }
        if gated?.playing == true {
            pendingAutoOfferCheck = false
            cancelAutoStreamOffer(matching: gated)
        } else if gated?.playing == false {
            if pendingAutoOfferCheck {
                pendingAutoOfferCheck = false
                offerPausedMedia()
            } else if wasPlaying {
                offerPausedMedia()
            }
        }
    }

    /// Video-call apps: never mirror.
    static func isCallTitle(_ title: String) -> Bool {
        LocalMediaWatcher.isCallTitle(title)
    }

    func handleMacMediaInfo(_ info: MediaRemoteSource.Info?) {
        guard isMacMediaMirrorEnabled else { return }
        guard let info, !Self.isCallTitle(info.title) else {
            sendMacMediaClear()
            macMediaState = nil
            macMediaKey = nil
            return
        }
        // Loop guard (entry gate is handleMediaRemoteInfo; kept as defense):
        // bridge echo must never be re-mirrored to the phone as Mac media.
        if Self.isPhoneMediaEcho(info, phone: mediaState) {
            macMediaState = nil
            return
        }
        let key = "\(info.title)|\(info.artist)|\(info.playing)|\(info.posSec)|\(info.durSec)"
        // posSec is extrapolated to send time above; seeks ride BLE via the
        // key. Helper emits on change events only, so no polling flood.
        // macMediaState is set only when a frame was actually sent, so the
        // Device tab subtitle never claims a mirror the phone did not get.
        guard key != macMediaKey else { return }
        guard isGattConnected else { return }
        macMediaKey = key
        macMediaState = PhoneMediaState(
            appHash: 0, pkg: "mac", track: info.title, artist: info.artist,
            playing: info.playing, posSec: info.posSec, durSec: info.durSec)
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
