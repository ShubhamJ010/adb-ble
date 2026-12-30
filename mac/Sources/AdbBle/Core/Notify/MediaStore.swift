import Foundation
import Observation

@Observable
final class MediaStore: SettingsAccessing {
    struct Dependencies {
        let isGattConnected: () -> Bool
        let isMacMediaMirrorEnabled: () -> Bool
        let isAutoVideoHandoverEnabled: () -> Bool
        let lastMediaWasPlaying: () -> Bool
        let setLastMediaWasPlaying: (Bool) -> Void
        let pendingAutoOfferCheck: () -> Bool
        let setPendingAutoOfferCheck: (Bool) -> Void
        let offerPausedMedia: () -> Void
        let cancelAutoStreamOffer: (MediaRemoteSource.Info?) -> Void
        let writeMacMediaState: ([String: Any]) -> Void
        let settings: AppModelSettingsStore
        let ble: BleLink
        let endpoint: () -> Endpoint?
        let phoneHttpPort: () -> Int
        let topAppLabel: (UInt16) -> String?
        let bumpIconCacheEpoch: () -> Void
    }

    var macMediaState: PhoneMediaState?
    @ObservationIgnored var mediaRemoteSource = MediaRemoteSource()
    @ObservationIgnored var macMediaKey: String?
    var lastMediaInfo: MediaRemoteSource.Info?
    var mediaState: PhoneMediaState?

    @ObservationIgnored private var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var settings: AppModelSettingsStore { dependencies!.settings }
    var ble: BleLink { dependencies!.ble }

    // MARK: - Mac -> Android media mirror (inverse of MacNowPlayingBridge)

    func applyMacMediaMirrorState() {
        updateMediaRemoteHelper()
        guard let dependencies else { return }
        if !dependencies.isMacMediaMirrorEnabled() {
            sendMacMediaClear()
            macMediaState = nil
            macMediaKey = nil
        } else {
            // Send current playback now, not at the next track change.
            mediaRemoteSource.refresh()
        }
    }

    /// Helper runs only while BLE is live and a media feature needs it.
    /// With both toggles off nothing reads live updates, so the helper (and
    /// its Python process) stays stopped. A manual stream tap starts it for
    /// one fetch and stops it again. Reconnect restarts via handleGattStatus.
    func updateMediaRemoteHelper() {
        guard let dependencies else { return }
        if dependencies.isGattConnected() &&
            (dependencies.isMacMediaMirrorEnabled() || dependencies.isAutoVideoHandoverEnabled()) {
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
        guard let dependencies else { return }
        let wasPlaying = dependencies.lastMediaWasPlaying()
        // Gate bridge echo before stash/handover: phone media must neither
        // drive auto offers nor supply a resume position for them.
        let gated: MediaRemoteSource.Info? = info.flatMap {
            Self.isPhoneMediaEcho($0, phone: mediaState) ? nil : $0
        }
        lastMediaInfo = gated
        if let gated { dependencies.setLastMediaWasPlaying(gated.playing) }
        if dependencies.isMacMediaMirrorEnabled() {
            handleMacMediaInfo(gated)
        }
        guard dependencies.isAutoVideoHandoverEnabled() else { return }
        if gated?.playing == true {
            dependencies.setPendingAutoOfferCheck(false)
            dependencies.cancelAutoStreamOffer(gated)
        } else if gated?.playing == false {
            if dependencies.pendingAutoOfferCheck() {
                dependencies.setPendingAutoOfferCheck(false)
                dependencies.offerPausedMedia()
            } else if wasPlaying {
                dependencies.offerPausedMedia()
            }
        }
    }

    /// Video-call apps: never mirror.
    static func isCallTitle(_ title: String) -> Bool {
        LocalMediaWatcher.isCallTitle(title)
    }

    func handleMacMediaInfo(_ info: MediaRemoteSource.Info?) {
        guard let dependencies, dependencies.isMacMediaMirrorEnabled() else { return }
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
        guard dependencies.isGattConnected() else { return }
        macMediaKey = key
        macMediaState = PhoneMediaState(
            appHash: 0, pkg: "mac", track: info.title, artist: info.artist,
            playing: info.playing, posSec: info.posSec, durSec: info.durSec)
        dependencies.writeMacMediaState([
            "track": info.title, "artist": info.artist, "playing": info.playing,
            "pos": info.posSec, "dur": info.durSec
        ])
    }

    func macMediaCommand(_ cmd: String) {
        guard dependencies?.isMacMediaMirrorEnabled() == true else { return }
        // Toggle arrives as play/pause from the phone (it knows current state).
        mediaRemoteSource.send(cmd)
    }


    func phoneMirrorEnabledChanged(_ enabled: Bool) {
        if !enabled {
            mediaState = nil
            MacNowPlayingBridge.shared.clear()
        }
    }

    func nowPlayingBridgeEnabledChanged(_ enabled: Bool, phoneMirrorEnabled: Bool) {
        if enabled, let mediaState, phoneMirrorEnabled {
            MacNowPlayingBridge.shared.update(media: mediaState)
        } else if !enabled {
            MacNowPlayingBridge.shared.clear()
        }
    }

    func sendMediaCommand(_ cmd: String) {
        if cmd == "play" || cmd == "pause", let current = mediaState {
            let newPlaying = (cmd == "play")
            let updated = PhoneMediaState(
                appHash: current.appHash,
                pkg: current.pkg,
                track: current.track,
                artist: current.artist,
                playing: newPlaying,
                posSec: current.posSec,
                durSec: current.durSec,
                artHash: current.artHash
            )
            mediaState = updated
            if isPhoneNowPlayingBridgeEnabled {
                MacNowPlayingBridge.shared.update(media: updated)
            }
        }
        ble.writeNotifCommand(opcode: 0x13, body: ["cmd": cmd])
    }

    func handlePhoneMediaState(_ dict: [String: Any]) {
        guard isNotifForwardEnabled, isPhoneMediaMirrorEnabled else { return }
        let pkg = (dict["pkg"] as? String) ?? ""
        let appHash = UInt16(truncatingIfNeeded: (dict["app"] as? Int64) ?? Int64(CborCodec.appHash16(pkg)))
        let track = (dict["track"] as? String) ?? ""
        let artist = (dict["artist"] as? String) ?? ""
        let playing = (dict["playing"] as? Bool) ?? false
        let pos = Int((dict["pos"] as? Int64) ?? 0)
        let dur = Int((dict["dur"] as? Int64) ?? 0)
        let artHash = dict["ah"] as? String

        let nextState: PhoneMediaState? = (track.isEmpty && artist.isEmpty) ? nil : PhoneMediaState(
            appHash: appHash,
            pkg: pkg,
            track: track,
            artist: artist,
            playing: playing,
            posSec: pos,
            durSec: dur,
            artHash: artHash
        )
        mediaState = nextState
        if isPhoneNowPlayingBridgeEnabled {
            MacNowPlayingBridge.shared.update(media: nextState)
        }

        guard let nextState else { return }

        let needsArt = (artHash != nil && !artHash!.isEmpty && IconCache.shared.cachedAlbumArtURL(for: artHash!) == nil)
        let needsIcon = (!pkg.isEmpty && IconCache.shared.cachedIconURL(for: appHash) == nil)
        guard needsArt || needsIcon else { return }

        let ep = self.dependencies?.endpoint()
        let port = self.dependencies?.phoneHttpPort() ?? 0
        let fetcher = self.ble.makeL2capFetcher()
        let label = self.dependencies?.topAppLabel(appHash) ?? pkg
        Task { @MainActor [weak self] in
            async let artURL: URL? = needsArt && artHash != nil
                ? IconCache.shared.ensureAlbumArt(hash: artHash!, endpoint: ep, httpPort: port, l2capFetcher: fetcher)
                : nil
            async let iconURL: URL? = needsIcon
                ? IconCache.shared.ensureAppIcon(pkg: pkg, hash: appHash, label: label, versionCode: 0, endpoint: ep, httpPort: port, l2capFetcher: fetcher)
                : nil
            let (fetchedArt, fetchedIcon) = await (artURL, iconURL)
            guard let self else { return }
            if fetchedArt != nil || fetchedIcon != nil {
                self.dependencies?.bumpIconCacheEpoch()
            }
            if fetchedArt != nil, mediaState?.artHash == nextState.artHash, self.isPhoneNowPlayingBridgeEnabled {
                MacNowPlayingBridge.shared.update(media: mediaState)
            }
        }
    }

    private func sendMacMediaClear() {
        guard macMediaState != nil, let dependencies, dependencies.isGattConnected() else { return }
        dependencies.writeMacMediaState(["clear": true])
    }
}
