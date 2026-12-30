import AppKit
import Foundation
import SwiftUI

extension AppModel {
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
        media.mediaState = nextState
        if isPhoneNowPlayingBridgeEnabled {
            MacNowPlayingBridge.shared.update(media: nextState)
        }

        guard let nextState else { return }

        let needsArt = (artHash != nil && !artHash!.isEmpty && IconCache.shared.cachedAlbumArtURL(for: artHash!) == nil)
        let needsIcon = (!pkg.isEmpty && IconCache.shared.cachedIconURL(for: appHash) == nil)
        guard needsArt || needsIcon else { return }

        let ep = endpoint
        let port = phoneHttpPort
        let fetcher = makeL2capFetcher()
        let label = appList.topApps.first(where: { $0.hash == appHash })?.label ?? pkg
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
                self.appList.iconCacheEpoch += 1
            }
            if fetchedArt != nil, self.media.mediaState?.artHash == nextState.artHash, self.isPhoneNowPlayingBridgeEnabled {
                MacNowPlayingBridge.shared.update(media: self.media.mediaState)
            }
        }
    }

    func persistNotifHistory() {
        // Encoding 100 entries on the main actor stalls the UI during notif bursts;
        // coalesce rapid updates and encode off the main thread.
        notifications.persistNotifWork?.cancel()
        let snapshot = notifications.notifHistory
        let defaults = self.defaults
        let work = DispatchWorkItem {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            defaults.set(data, forKey: Keys.notifHistory)
        }
        notifications.persistNotifWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.75, execute: work)
    }

    /// Toggles link-specific notifications with rich domain and "Open Link" button.
    func setLinkNotify(_ enabled: Bool) {
        guard enabled != isLinkNotifyEnabled else { return }
        isLinkNotifyEnabled = enabled
        if enabled {
            MacNotificationHub.shared.requestAuthorization()
        }
        link.applySmartSyncState()
        appendLog("link notifications: \(enabled ? "on" : "off")")
    }

    func setLinkPreviews(_ enabled: Bool) {
        guard enabled != isLinkPreviewsEnabled else { return }
        isLinkPreviewsEnabled = enabled
        if enabled {
            for case .link(let text, _) in clipFeed {
                prefetchLinkPreviewIfNeeded(for: text)
            }
        }
        appendLog("link previews: \(enabled ? "on" : "off")")
    }

    /// On wake/reconnect with Smart Auto Sync, pull phone's latest clipboard.
    /// Only copies to Mac pasteboard if it is a genuinely new clip from the phone.
    func pullLatestPhoneClipOnReconnect() {
        ble.readLatestClip { [weak self] result in
            guard let self, case .success(let envelope) = result else { return }
            let deviceID = self.activeClipDeviceID
            let upsert = self.clipStore.upsertRemoteQuickText(
                deviceID: deviceID,
                seq: envelope.seq,
                lastCopiedAtMs: envelope.lastCopiedAtMs,
                text: envelope.text
            )
            if upsert.changed { self.publishClipboardState() }
            if envelope.seq > 0, self.clipStore.recordQuickSeq(deviceID: deviceID, seq: envelope.seq) {
                self.refreshClipHistory()
            }
            guard upsert.changed, let record = upsert.record else { return }
            let trimmed = record.trimmedText
            guard !trimmed.isEmpty else { return }
            if record.origin == ClipOrigin.macPush { return }

            // Skip echo: phone clip already matches Mac pasteboard
            let currentMacClip = NSPasteboard.general.string(forType: .string)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != currentMacClip else { return }

            self.copyToMacPasteboard(trimmed)
            self.device.lastSync = Date()
            self.notifyClipNotification(trimmed, source: "Phone")
            let preview = trimmed.count > 25 ? String(trimmed.prefix(25)) + "…" : trimmed
            self.appendLog("synced from phone on wake: \"\(preview)\"")
        }
    }

    func handleSystemWake(_ reason: String) {
        // Socket heal is not BLE-gated: it must run even when no live link
        // is wanted, or a vanished `control.sock` stays missing.
        ensureControlServer()
        guard link.wantsLiveLink else { return }
        // Sleep stopped the Mac share; wake restarts it when still wanted
        // (the isGattConnected early return below would otherwise skip it).
        syncMacShare()
        if link.isGattConnected {
            link.cancelReconnect()
            link.backoffStep = 0
            link.smartLinkPhase = .connected
            triggerDueFolderSyncs(reason: "wake")
            return
        }
        // An in-flight probe owns the retry. Cancelling it here would invalidate
        // its generation and leave the session with no scheduled probe.
        guard !ble.isProbing else { return }
        link.cancelReconnect()
        link.backoffStep = 0
        link.smartLinkPhase = .reconnecting
        appendLog("smart link: \(reason) · quick probe")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.link.wantsLiveLink else { return }
            if self.link.isGattConnected {
                self.link.smartLinkPhase = .connected
                self.link.nextReconnectAt = nil
                return
            }
            self.link.beginLinkSession(reason: reason)
        }
    }

    func observeSystemWake() {
        let center = NSWorkspace.shared.notificationCenter
        // A mount across sleep would answer Finder with a dead Wi-Fi route.
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.caffeinate.stop(reason: "Mac sleep")
                self?.unmountStorage(notifyPhone: false)
                self?.stopMacShare()
            }
        }
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.caffeinate.stop(reason: "display sleep") }
        }
        center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.caffeinate.stop(reason: "session inactive") }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.caffeinate.stop(reason: "screen locked")
                self?.setMacShareScreenLocked(true)
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.setMacShareScreenLocked(false) }
        }
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake("screen wake") }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake("system wake") }
        }
        center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.setMacShareScreenLocked(false)
                self?.syncMacShare()
                self?.handleSystemWake("Mac unlock")
                if let self, !self.isInQuietHours {
                    PhoneNotificationBanners.shared.flushQuietQueueIfNeeded(inQuietHours: false)
                }
            }
        }
    }
}
