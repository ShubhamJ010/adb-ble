import Foundation
import SwiftUI

extension NotificationStore {
    var filteredNotifHistory: [NotifEntry] {
        if notifShowAll {
            var seen = Set(notifHistory.map(\.notifKey))
            var merged = notifHistory
            for entry in otherActiveNotifs where seen.insert(entry.notifKey).inserted {
                merged.append(entry)
            }
            return merged.sorted { $0.timestamp > $1.timestamp }
        }
        return notifHistory.filter { entry in
            if let filterHash = notifFilterAppHash, entry.appHash != filterHash {
                return false
            }
            return true
        }
    }

    func setNotifShowAll(_ enabled: Bool) {
        if enabled {
            notifFilterAppHash = nil
            notifShowAll = true
            fetchOtherActiveNotifs()
        } else {
            notifShowAll = false
            clearOtherActiveNotifs()
        }
    }

    func clearOtherActiveNotifs() {
        otherNotifsTask?.cancel()
        otherNotifsTask = nil
        isLoadingOtherNotifs = false
        otherActiveNotifs = []
    }

    /// One-shot lazy fetch of currently active non-top notifications (in-memory only).

    func fetchOtherActiveNotifs() {
        guard link.isGattConnected else {
            clearOtherActiveNotifs()
            return
        }
        otherNotifsTask?.cancel()
        isLoadingOtherNotifs = true
        let ep = endpoint
        let port = phoneHttpPort
        let fetcher = ble.makeL2capFetcher()
        otherNotifsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.isLoadingOtherNotifs = false
                }
            }
            var activePort = port
            if activePort <= 0, let info = await self.requestImagePort(), info.port > 0 {
                activePort = info.port
                self.phoneHttpPort = info.port
            }
            let path = "/notif/active"
            var data: Data?
            if let ep, ep.isDiscovered, activePort > 0,
               let url = URL(string: "http://\(ep.ip):\(activePort)\(path)") {
                let key = PhoneHttp.httpKey(ip: ep.ip, port: activePort)
                if !PhoneHttp.shouldSkipHttp(key) {
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 4.0
                    PhoneHttp.authorize(&req)
                    if let (body, resp) = try? await URLSession.shared.data(for: req),
                       let http = resp as? HTTPURLResponse {
                        PhoneHttp.recordHttpStatus(key, status: http.statusCode)
                        if (200...299).contains(http.statusCode) {
                            data = body
                        }
                    } else {
                        PhoneHttp.recordHttpStatus(key, status: nil)
                    }
                }
            }
            if data == nil, let fetcher {
                data = await fetcher(path)
            }
            guard !Task.isCancelled, self.notifShowAll else { return }
            guard let data, let rows = (try? CborCodec.decode(data)) as? [[String: Any]] else { return }
            self.otherActiveNotifs = rows.compactMap { dict in
                guard let nk = dict["nk"] as? String else { return nil }
                let pkg = (dict["pkg"] as? String) ?? ""
                let appHash = UInt16(truncatingIfNeeded: (dict["h"] as? Int64) ?? Int64(CborCodec.appHash16(pkg)))
                let appLabel = (dict["app"] as? String) ?? pkg
                let title = (dict["t"] as? String) ?? ""
                let body = (dict["b"] as? String) ?? ""
                let tsSec = (dict["ts"] as? Int64) ?? Int64(Date().timeIntervalSince1970)
                let sender = (dict["sn"] as? String) ?? title
                let canReply = (dict["ri"] as? Bool) ?? false
                let canMarkRead = (dict["mr"] as? Bool) ?? false
                return NotifEntry(
                    id: UUID(),
                    notifKey: nk,
                    appHash: appHash,
                    pkg: pkg,
                    appLabel: appLabel,
                    title: title,
                    body: body,
                    senderName: sender,
                    category: "generic",
                    priority: 0,
                    canReply: canReply,
                    canMarkRead: canMarkRead,
                    imageKey: nil,
                    contactHash: nil,
                    timestamp: Date(timeIntervalSince1970: TimeInterval(tsSec))
                )
            }
        }
    }

    func setNotifForwardEnabled(_ enabled: Bool) {
        guard enabled != isNotifForwardEnabled else { return }
        isNotifForwardEnabled = enabled
        if enabled {
            ble.setNotifForwarding(true)
            MacNotificationHub.shared.requestAuthorization()
            syncPhoneNotifSettings()
        } else {
            // Config write first, unsubscribe second, so the phone stops
            // forwarding itself even if the unsubscribe lands first.
            syncPhoneNotifSettings()
            ble.setNotifForwarding(false)
            activeCall = nil
            media.mediaState = nil
            MacNowPlayingBridge.shared.clear()
        }
        appendLog("notification forwarding: \(enabled ? "on" : "off")")
    }

    func setScreenGateEnabled(_ enabled: Bool) {
        guard enabled != isScreenGateEnabled else { return }
        isScreenGateEnabled = enabled
    }

    func setDndSyncEnabled(_ enabled: Bool) {
        guard enabled != isDndSyncEnabled else { return }
        isDndSyncEnabled = enabled
    }

    func setQuietHoursEnabled(_ enabled: Bool) {
        guard enabled != isQuietHoursEnabled else { return }
        isQuietHoursEnabled = enabled
    }

    func sound(forPkg pkg: String) -> NotifSound {
        guard let raw = appSounds[pkg], let val = NotifSound(rawValue: raw) else {
            return .default
        }
        return val
    }

    func setSound(_ sound: NotifSound, forPkg pkg: String) {
        appSounds[pkg] = sound.rawValue
        defaults.set(appSounds, forKey: Keys.appSounds)
    }

    func requestPhonePermissions() {
        ble.writeNotifCommand(opcode: 0x14)
        appendLog("requested phone notification/usage permissions")
    }

    func replyToNotif(notifKey: String, text: String) {
        ble.writeNotifCommand(opcode: 0x10, body: ["nk": notifKey, "text": text])
        if let idx = notifHistory.firstIndex(where: { $0.notifKey == notifKey }) {
            notifHistory[idx].replied = true
            persistNotifHistory()
        }
        appendLog("replied to notification on phone")
    }

    func removeNotifLocally(notifKey: String) {
        let before = notifHistory.count
        notifHistory.removeAll { $0.notifKey == notifKey }
        otherActiveNotifs.removeAll { $0.notifKey == notifKey }
        if notifHistory.count != before {
            persistNotifHistory()
        }
        decrementMenuBarNotification()
        PhoneNotificationBanners.shared.removeDelivered(notifKey: notifKey)
    }

    /// Triggers the Android notification's native Mark-as-Read action (for apps
    /// with `canMarkRead`) and removes the card from the Mac app.

    func markNotifRead(notifKey: String) {
        ble.writeNotifCommand(opcode: 0x11, body: ["nk": notifKey])
        removeNotifLocally(notifKey: notifKey)
    }

    /// Swipe-right action: removes the notification from the Mac app and banner
    /// while leaving it untouched on the Android phone.

    func clearNotifFromMac(notifKey: String) {
        removeNotifLocally(notifKey: notifKey)
    }

    /// Swipe-left / Dismiss action: removes the notification from the Mac app
    /// and dismisses it on the Android phone.

    func dismissNotif(notifKey: String) {
        ble.writeNotifCommand(opcode: 0x02, body: ["nk": notifKey])
        removeNotifLocally(notifKey: notifKey)
    }

    /// Banner body click: tap the notification on the phone (fires its
    /// content intent — e.g. opens the WhatsApp chat), then open that app
    /// in single-app mirror; START_APP moves its task, chat included, to
    /// the virtual display. The banner stays in history; the phone-side
    /// tap dismisses the shade notification itself.

    func openNotifApp(notifKey: String, pkg: String?) {
        ble.writeNotifCommand(opcode: BleProtocol.notifOpTap, body: ["nk": notifKey])
        let target = pkg
            ?? notifHistory.first { $0.notifKey == notifKey }?.pkg
            ?? otherActiveNotifs.first { $0.notifKey == notifKey }?.pkg
        guard let target, MirrorTarget.isValidPackageName(target) else { return }
        appendLog("notification tap · open \(target) in single-app mirror")
        dependencies?.openMirrorForNotification(target)
    }

    func clearNotifHistory() {
        notifHistory.removeAll()
        otherActiveNotifs.removeAll()
        persistNotifHistory()
        clearMenuBarNotifications()
    }

    func clearMenuBarNotifications() {
        menuBarNotificationTask?.cancel()
        menuBarNotificationTask = nil
        menuBarNotificationCount = 0
    }
}

extension NotificationStore {
    var isPhoneDndOn: Bool {
        phoneDndFilter == 2 || phoneDndFilter == 3 || phoneDndFilter == 4
    }
}
