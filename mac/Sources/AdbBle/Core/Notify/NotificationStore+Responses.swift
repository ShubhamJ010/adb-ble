import AppKit
import Foundation
import SwiftUI

extension NotificationStore {
    func bumpMenuBarNotification() {
        guard !isNotificationsPresented, !isInQuietHours else { return }
        menuBarNotificationCount += 1
        menuBarNotificationTask?.cancel()
        menuBarNotificationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled else { return }
            self?.menuBarNotificationCount = 0
        }
    }

    func decrementMenuBarNotification() {
        if menuBarNotificationCount > 1 {
            menuBarNotificationCount -= 1
        } else {
            clearMenuBarNotifications()
        }
    }

    func respondToCall(_ action: String) {
        guard activeCall != nil else { return }
        #if DEBUG
        if !isStubCall { ble.writeNotifCommand(opcode: 0x12, body: ["action": action]) }
        #else
        ble.writeNotifCommand(opcode: 0x12, body: ["action": action])
        #endif
        switch action {
        case "accept":
            // Switch the pill immediately; the phone confirms with "active".
            activeCall?.state = "active"
        case "reject":
            activeCall = nil
            #if DEBUG
            isStubCall = false
            #endif
        default:
            break
        }
    }

    func handleNotifConfig(_ dict: [String: Any]) {
        if let hp = (dict["httpPort"] as? Int64).map(Int.init) { phoneHttpPort = hp }
        if let token = dict["httpToken"] as? String, token.count == PhoneHttp.tokenLength {
            PhoneHttp.setToken(token)
        }
        if let uPerm = dict["usagePerm"] as? Bool { phoneUsagePermGranted = uPerm }
        if let nPerm = dict["notifPerm"] as? Bool { phoneNotifPermGranted = nPerm }
        if let dnd = (dict["dnd"] as? Int64).map(Int.init) { phoneDndFilter = dnd }
        if let rawRetention = (dict["clipRetentionHours"] as? Int64).map(Int.init) {
            let hours = MacClipStore.clampRetention(rawRetention)
            if hours != clipboard.clipRetentionHours {
                clipboard.clipRetentionHours = hours
                defaults.set(hours, forKey: Keys.clipRetentionHours)
                clipStore.setRetentionHours(hours)
                dependencies?.publishClipboardState()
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
                l2capFetcher: ble.makeL2capFetcher()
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

        notifHistory.removeAll { $0.notifKey == nk }
        notifHistory.insert(entry, at: 0)
        if notifHistory.count > 100 {
            notifHistory = Array(notifHistory.prefix(100))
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
                l2capFetcher: ble.makeL2capFetcher()
            )
        )
    }

    func handlePhoneNotifDelta(_ dict: [String: Any]) {
        guard isNotifForwardEnabled, let nk = dict["nk"] as? String else { return }
        guard let idx = notifHistory.firstIndex(where: { $0.notifKey == nk }) else { return }
        if let t = dict["t"] as? String { notifHistory[idx].title = t }
        if let b = dict["b"] as? String { notifHistory[idx].body = b }
        persistNotifHistory()

        let updated = notifHistory[idx]
        let ver = appList.topApps.first(where: { $0.hash == updated.appHash })?.versionCode ?? 0
        presentPhoneNotif(updated, sound: .none, versionCode: ver)
    }

    func handlePhoneNotifRemoved(_ nk: String) {
        // VoIP call notification gone = call over (no telephony "ended").
        if activeCall?.notifKey == nk {
            activeCall = nil
            #if DEBUG
            isStubCall = false
            #endif
        }
        removeNotifLocally(notifKey: nk)
    }

    func handlePhoneCallState(_ dict: [String: Any]) {
        guard isNotifForwardEnabled, let state = dict["state"] as? String else { return }
        #if DEBUG
        // A real call supersedes any preview stub.
        isStubCall = false
        #endif
        guard state != "ended" else {
            // VoIP "ended" carries the call's notification key; ignore a
            // stale end for a call that is no longer the active one.
            if let nk = dict["nk"] as? String, let activeKey = activeCall?.notifKey, activeKey != nk { return }
            activeCall = nil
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
        let sameCall = activeCall.map { existing in
            if let incomingKey, let existingKey = existing.notifKey { return incomingKey == existingKey }
            return existing.state != "ended"
        } ?? false
        let base = sameCall ? activeCall : nil
        let mergedName = incomingName ?? base?.name ?? ""
        let call = PhoneCallState(
            state: state,
            name: mergedName,
            number: incomingNumber ?? base?.number,
            contactHash: incomingHash ?? base?.contactHash,
            notifKey: incomingKey ?? base?.notifKey
        )
        if activeCall != call {
            activeCall = call
        }
    }

    /// App icon for the single-app mirror target, fetched from the phone
    /// icon endpoint (cached on disk by IconCache). Used as the Dock icon
    /// while the mirror window shows that app.

    func loadCallAvatar(hash: String) async -> NSImage? {
        if let cached = IconCache.shared.cachedContactImage(for: hash) { return cached }
        guard let url = await IconCache.shared.ensureContactPhoto(
            hash: hash,
            endpoint: endpoint,
            httpPort: phoneHttpPort,
            l2capFetcher: ble.makeL2capFetcher()
        ) else { return nil }
        return NSImage(contentsOf: url)
    }
}
