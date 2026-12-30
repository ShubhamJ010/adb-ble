import AppKit
import Foundation
import SwiftUI

extension AppModel {
    func bumpMenuBarNotification() {
        guard !isNotificationsPresented, !isInQuietHours else { return }
        notifications.menuBarNotificationCount += 1
        notifications.menuBarNotificationTask?.cancel()
        notifications.menuBarNotificationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled else { return }
            self?.notifications.menuBarNotificationCount = 0
        }
    }

    func decrementMenuBarNotification() {
        if notifications.menuBarNotificationCount > 1 {
            notifications.menuBarNotificationCount -= 1
        } else {
            clearMenuBarNotifications()
        }
    }

    func respondToCall(_ action: String) {
        guard notifications.activeCall != nil else { return }
        #if DEBUG
        if !notifications.isStubCall { ble.writeNotifCommand(opcode: 0x12, body: ["action": action]) }
        #else
        ble.writeNotifCommand(opcode: 0x12, body: ["action": action])
        #endif
        switch action {
        case "accept":
            // Switch the pill immediately; the phone confirms with "active".
            notifications.activeCall?.state = "active"
        case "reject":
            notifications.activeCall = nil
            #if DEBUG
            notifications.isStubCall = false
            #endif
        default:
            break
        }
    }

    func sendMediaCommand(_ cmd: String) {
        if cmd == "play" || cmd == "pause", let current = media.mediaState {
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
            media.mediaState = updated
            if isPhoneNowPlayingBridgeEnabled {
                MacNowPlayingBridge.shared.update(media: updated)
            }
        }
        ble.writeNotifCommand(opcode: 0x13, body: ["cmd": cmd])
    }

    /// Reads the live PSM on each call, so a restarted phone listen socket is
    /// picked up instead of pinning a dead channel captured at subscription time.
    func makeL2capFetcher() -> ((String) async -> Data?)? {
        return { [weak self] path in
            guard let self, let psm = await self.ble.ensureL2capPsm() else { return nil }
            return await self.ble.fetchViaL2cap(psm: psm, path: path)
        }
    }

    func handleNotifConfig(_ dict: [String: Any]) {
        if let hp = (dict["httpPort"] as? Int64).map(Int.init) { phoneHttpPort = hp }
        if let token = dict["httpToken"] as? String, token.count == PhoneHttp.tokenLength {
            PhoneHttp.setToken(token)
        }
        if let uPerm = dict["usagePerm"] as? Bool { notifications.phoneUsagePermGranted = uPerm }
        if let nPerm = dict["notifPerm"] as? Bool { notifications.phoneNotifPermGranted = nPerm }
        if let dnd = (dict["dnd"] as? Int64).map(Int.init) { notifications.phoneDndFilter = dnd }
        if let rawRetention = (dict["clipRetentionHours"] as? Int64).map(Int.init) {
            let hours = MacClipStore.clampRetention(rawRetention)
            if hours != clipboard.clipRetentionHours {
                clipboard.clipRetentionHours = hours
                defaults.set(hours, forKey: Keys.clipRetentionHours)
                clipStore.setRetentionHours(hours)
                publishClipboardState()
            }
        }

        if let rawApps = dict["apps"] as? [[String: Any]] {
            let parsed: [TopAppInfo] = rawApps.compactMap { m in
                guard let pkg = m["pkg"] as? String else { return nil }
                let h = UInt16(truncatingIfNeeded: (m["h"] as? Int64) ?? Int64(CborCodec.appHash16(pkg)))
                let label = (m["label"] as? String) ?? pkg
                let iv = (m["iv"] as? Int64) ?? 1
                let mins = Int((m["min"] as? Int64) ?? 0)
                let ix = Int((m["ix"] as? Int64) ?? 0)
                let sc = Int((m["sc"] as? Int64) ?? 0)
                let on = (m["on"] as? Bool) ?? true
                let pin = (m["pin"] as? Bool) ?? false
                return TopAppInfo(hash: h, pkg: pkg, label: label, versionCode: iv, foregroundMinutes: mins, interactions: ix, score: sc, enabled: on, pinned: pin)
            }
            appList.topApps = parsed.sorted { $0.pinned && !$1.pinned }

            let activeHashes = appList.phoneInstalledApps.isEmpty
                ? Set(appList.topApps.map(\.hash))
                : Set(appList.phoneInstalledApps.map { CborCodec.appHash16($0.pkg) })
            IconCache.shared.pruneStale(activeHashes: activeHashes)

            // Prefetch missing/outdated icons in a single /app/icons sprite bundle when on Wi-Fi (or L2CAP fallback)
            let batchInput = appList.topApps.map { ($0.pkg, $0.hash, $0.label, $0.versionCode) }
            IconCache.shared.prefetchBatch(
                apps: batchInput,
                endpoint: endpoint,
                httpPort: phoneHttpPort,
                l2capFetcher: makeL2capFetcher()
            ) { [weak self] in
                self?.appList.iconCacheEpoch += 1
            }
        }
    }

    func handlePhoneNotif(_ dict: [String: Any]) {
        guard isNotifForwardEnabled else { return }
        guard let nk = dict["nk"] as? String else { return }
        let pkg = (dict["pkg"] as? String) ?? ""
        let appHash = UInt16(truncatingIfNeeded: (dict["h"] as? Int64) ?? Int64(CborCodec.appHash16(pkg)))
        let appLabel = (dict["app"] as? String) ?? appList.topApps.first(where: { $0.hash == appHash })?.label ?? pkg
        let title = (dict["t"] as? String) ?? ""
        let body = (dict["b"] as? String) ?? ""
        let tsSec = (dict["ts"] as? Int64) ?? Int64(Date().timeIntervalSince1970)
        let prio = Int((dict["p"] as? Int64) ?? 1)
        let ver = (dict["iv"] as? Int64) ?? 0
        let canReply = (dict["ri"] as? Bool) ?? false
        let canMarkRead = (dict["mr"] as? Bool) ?? false
        let cat = (dict["ct"] as? String) ?? "generic"
        let sender = (dict["sn"] as? String) ?? title
        let imgKey = dict["ih"] as? String
        let contactHash = dict["ch"] as? String

        let entry = NotifEntry(
            id: UUID(),
            notifKey: nk,
            appHash: appHash,
            pkg: pkg,
            appLabel: appLabel,
            title: title,
            body: body,
            senderName: sender,
            category: cat,
            priority: prio,
            canReply: canReply,
            canMarkRead: canMarkRead,
            imageKey: imgKey,
            contactHash: contactHash,
            timestamp: Date(timeIntervalSince1970: TimeInterval(tsSec))
        )

        notifications.notifHistory.removeAll { $0.notifKey == nk }
        notifications.notifHistory.insert(entry, at: 0)
        if notifications.notifHistory.count > 100 {
            notifications.notifHistory = Array(notifications.notifHistory.prefix(100))
        }
        persistNotifHistory()
        bumpMenuBarNotification()

        presentPhoneNotif(entry, sound: sound(forPkg: pkg), versionCode: ver)
    }

    /// Single path for delivering a forwarded notification banner, so every
    /// caller supplies the same endpoint/cache context.
    func presentPhoneNotif(_ entry: NotifEntry, sound: NotifSound, versionCode: Int64) {
        PhoneNotificationBanners.shared.presentNotification(
            entry,
            sound: sound,
            inQuietHours: isInQuietHours,
            appVersionCode: versionCode,
            delivery: NotificationDeliveryContext(
                endpoint: endpoint,
                httpPort: phoneHttpPort,
                l2capFetcher: makeL2capFetcher()
            )
        )
    }

    func handlePhoneNotifDelta(_ dict: [String: Any]) {
        guard isNotifForwardEnabled, let nk = dict["nk"] as? String else { return }
        guard let idx = notifications.notifHistory.firstIndex(where: { $0.notifKey == nk }) else { return }
        if let t = dict["t"] as? String { notifications.notifHistory[idx].title = t }
        if let b = dict["b"] as? String { notifications.notifHistory[idx].body = b }
        persistNotifHistory()

        let updated = notifications.notifHistory[idx]
        let ver = appList.topApps.first(where: { $0.hash == updated.appHash })?.versionCode ?? 0
        presentPhoneNotif(updated, sound: .none, versionCode: ver)
    }

    func handlePhoneNotifRemoved(_ nk: String) {
        // VoIP call notification gone = call over (no telephony "ended").
        if notifications.activeCall?.notifKey == nk {
            notifications.activeCall = nil
            #if DEBUG
            notifications.isStubCall = false
            #endif
        }
        removeNotifLocally(notifKey: nk)
    }

    func handlePhoneCallState(_ dict: [String: Any]) {
        guard isNotifForwardEnabled, let state = dict["state"] as? String else { return }
        #if DEBUG
        // A real call supersedes any preview stub.
        notifications.isStubCall = false
        #endif
        guard state != "ended" else {
            // VoIP "ended" carries the call's notification key; ignore a
            // stale end for a call that is no longer the active one.
            if let nk = dict["nk"] as? String, let activeKey = notifications.activeCall?.notifKey, activeKey != nk { return }
            notifications.activeCall = nil
            return
        }
        let rawName = (dict["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let incomingName = (rawName.isEmpty || rawName.caseInsensitiveCompare("Incoming Call") == .orderedSame) ? nil : rawName
        let rawNumber = (dict["number"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let incomingNumber = (rawNumber?.isEmpty == false) ? rawNumber : nil
        let rawHash = dict["ch"] as? String
        let incomingHash = (rawHash?.isEmpty == false) ? rawHash : nil
        let incomingKey = dict["nk"] as? String
        // Merge partial updates so telephony OFFHOOK without extras never wipes a known caller or photo.
        let sameCall = notifications.activeCall.map { existing in
            if let incomingKey, let existingKey = existing.notifKey { return incomingKey == existingKey }
            return existing.state != "ended"
        } ?? false
        let base = sameCall ? notifications.activeCall : nil
        let mergedName = incomingName ?? base?.name ?? ""
        let call = PhoneCallState(
            state: state,
            name: mergedName,
            number: incomingNumber ?? base?.number,
            contactHash: incomingHash ?? base?.contactHash,
            notifKey: incomingKey ?? base?.notifKey
        )
        if notifications.activeCall != call {
            notifications.activeCall = call
        }
    }

    /// App icon for the single-app mirror target, fetched from the phone
    /// icon endpoint (cached on disk by IconCache). Used as the Dock icon
    /// while the mirror window shows that app.
    func loadMirrorAppIcon(package: String) async -> NSImage? {
        let hash = CborCodec.appHash16(package)
        if let cached = IconCache.shared.cachedAppIconImage(for: hash) {
            if isSpotlightAppsEnabled,
               let installed = appList.phoneInstalledApps.first(where: { $0.pkg == package }) {
                SpotlightAppIndexer.shared.updateIcon(for: installed, deviceName: device.deviceName ?? "Android")
            }
            return cached
        }
        let label = appList.phoneInstalledApps.first(where: { $0.pkg == package })?.label
            ?? mirrorTargetLabel ?? package
        let ep = endpoint
        let port = phoneHttpPort
        let fetcher = makeL2capFetcher()
        guard let url = await IconCache.shared.ensureAppIcon(
            pkg: package, hash: hash, label: label, versionCode: 0,
            endpoint: ep, httpPort: port, l2capFetcher: fetcher
        ) else { return nil }
        return NSImage(contentsOf: url)
    }

    /// Fetches icons for the usage-ranked mirror app picker in parallel and
    /// bumps `iconCacheEpoch` when any icon lands.
    func prefetchMirrorAppIcons() {
        var apps = appList.phoneTopUsedApps
        // The picker's Opened row is not necessarily in the top 10.
        if let pinned = mirrorTargetPackage, !apps.contains(where: { $0.package == pinned }) {
            apps.append(PhoneUsedApp(
                package: pinned, label: mirrorTargetLabel ?? pinned, foregroundMinutes: 0))
        }
        guard !apps.isEmpty else { return }
        let missing = apps.filter {
            IconCache.shared.cachedAppIconImage(for: CborCodec.appHash16($0.package)) == nil
        }
        guard !missing.isEmpty else { return }
        let ep = endpoint
        let port = phoneHttpPort
        let fetcher = makeL2capFetcher()
        Task { @MainActor [weak self] in
            var fetched = false
            for app in missing {
                if Task.isCancelled { break }
                let hash = CborCodec.appHash16(app.package)
                let url = await IconCache.shared.ensureAppIcon(
                    pkg: app.package, hash: hash, label: app.label, versionCode: 0,
                    endpoint: ep, httpPort: port, l2capFetcher: fetcher)
                if url != nil { fetched = true }
            }
            if fetched { self?.appList.iconCacheEpoch += 1 }
        }
    }

    /// Contact photo for the call pill, fetched on demand when the cache misses.
    func loadCallAvatar(hash: String) async -> NSImage? {
        if let cached = IconCache.shared.cachedContactImage(for: hash) { return cached }
        guard let url = await IconCache.shared.ensureContactPhoto(
            hash: hash,
            endpoint: endpoint,
            httpPort: phoneHttpPort,
            l2capFetcher: makeL2capFetcher()
        ) else { return nil }
        return NSImage(contentsOf: url)
    }

}
