import AppKit
import Foundation
import MediaPlayer

/// Mirrors the phone's active media session into macOS `MPNowPlayingInfoCenter`
/// and routes Control Center / hardware media key commands back over BLE.
/// Purely event-driven: zero audio sessions and zero polling timers.
/// All `update` / `clear` / `configure` calls happen on the main thread (like `AppModel`).
final class MacNowPlayingBridge {
    static let shared = MacNowPlayingBridge()

    var onCommand: ((String) -> Void)?

    private var commandsRegistered = false
    private var isActive = false
    private var isPlaying = false
    private var lastPublishedKey: String?

    private init() {}

    func configure(onCommand: @escaping (String) -> Void) {
        self.onCommand = onCommand
    }

    func update(media: PhoneMediaState?) {
        guard let media else {
            clear()
            return
        }
        registerCommandsIfNeeded()
        setCommandsEnabled(true)
        isPlaying = media.playing

        let artImage = media.artHash.flatMap { IconCache.shared.cachedAlbumArtImage(for: $0) }
        let key = "\(media.pkg)|\(media.track)|\(media.artist)|\(media.playing)|\(media.posSec)|\(media.durSec)|\(media.artHash ?? "")|\(artImage != nil)"
        if key == lastPublishedKey { return }
        lastPublishedKey = key

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: media.track.isEmpty ? "Playing" : media.track,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: TimeInterval(media.posSec),
            MPNowPlayingInfoPropertyPlaybackRate: media.playing ? 1.0 : 0.0,
        ]
        if !media.artist.isEmpty {
            info[MPMediaItemPropertyArtist] = media.artist
        }
        if media.durSec > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = TimeInterval(media.durSec)
        }
        if let artImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artImage.size) { _ in artImage }
        }

        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = media.playing ? .playing : .paused
    }

    func clear() {
        guard isActive || lastPublishedKey != nil else { return }
        lastPublishedKey = nil
        isPlaying = false
        setCommandsEnabled(false)
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
    }

    private func registerCommandsIfNeeded() {
        guard !commandsRegistered else { return }
        commandsRegistered = true
        let cc = MPRemoteCommandCenter.shared()

        cc.playCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isActive else { return }
                self.onCommand?("play")
            }
            return .success
        }
        cc.pauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isActive else { return }
                self.onCommand?("pause")
            }
            return .success
        }
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isActive else { return }
                self.onCommand?(self.isPlaying ? "pause" : "play")
            }
            return .success
        }
        cc.nextTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isActive else { return }
                self.onCommand?("next")
            }
            return .success
        }
        cc.previousTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.isActive else { return }
                self.onCommand?("prev")
            }
            return .success
        }

        for cmd in [
            cc.seekForwardCommand, cc.seekBackwardCommand,
            cc.skipForwardCommand, cc.skipBackwardCommand,
            cc.changePlaybackPositionCommand, cc.changePlaybackRateCommand,
            cc.ratingCommand, cc.likeCommand, cc.dislikeCommand,
            cc.bookmarkCommand
        ] {
            cmd.isEnabled = false
        }
        setCommandsEnabled(false)
    }

    private func setCommandsEnabled(_ enabled: Bool) {
        guard isActive != enabled else { return }
        isActive = enabled
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = enabled
        cc.pauseCommand.isEnabled = enabled
        cc.togglePlayPauseCommand.isEnabled = enabled
        cc.nextTrackCommand.isEnabled = enabled
        cc.previousTrackCommand.isEnabled = enabled
    }
}
