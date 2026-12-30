import Foundation
import SwiftUI

extension AppModel {
    var isInQuietHours: Bool {
        guard isQuietHoursEnabled else { return false }
        let hour = Calendar.current.component(.hour, from: Date())
        if quietStartHour == quietEndHour { return false }
        if quietStartHour < quietEndHour {
            return hour >= quietStartHour && hour < quietEndHour
        } else {
            return hour >= quietStartHour || hour < quietEndHour
        }
    }

    var filteredNotifHistory: [NotifEntry] {
        if notifications.notifShowAll {
            var seen = Set(notifications.notifHistory.map(\.notifKey))
            var merged = notifications.notifHistory
            for entry in notifications.otherActiveNotifs where seen.insert(entry.notifKey).inserted {
                merged.append(entry)
            }
            return merged.sorted { $0.timestamp > $1.timestamp }
        }
        return notifications.notifHistory.filter { entry in
            if let filterHash = notifications.notifFilterAppHash, entry.appHash != filterHash {
                return false
            }
            return true
        }
    }

    func isOtherActiveNotif(_ notifKey: String) -> Bool {
        !notifications.notifHistory.contains { $0.notifKey == notifKey }
            && notifications.otherActiveNotifs.contains { $0.notifKey == notifKey }
    }

    func setNotifShowAll(_ enabled: Bool) {
        if enabled {
            notifications.notifFilterAppHash = nil
            notifications.notifShowAll = true
            fetchOtherActiveNotifs()
        } else {
            notifications.notifShowAll = false
            clearOtherActiveNotifs()
        }
    }

    func clearOtherActiveNotifs() {
        notifications.otherNotifsTask?.cancel()
        notifications.otherNotifsTask = nil
        notifications.isLoadingOtherNotifs = false
        notifications.otherActiveNotifs = []
    }

    /// One-shot lazy fetch of currently active non-top notifications (muted, view-only, in-memory only).
    func fetchOtherActiveNotifs() {
        guard link.isGattConnected else {
            clearOtherActiveNotifs()
            return
        }
        notifications.otherNotifsTask?.cancel()
        notifications.isLoadingOtherNotifs = true
        let ep = endpoint
        let port = phoneHttpPort
        let fetcher = makeL2capFetcher()
        notifications.otherNotifsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.notifications.isLoadingOtherNotifs = false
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
            guard !Task.isCancelled, self.notifications.notifShowAll else { return }
            guard let data, let rows = (try? CborCodec.decode(data)) as? [[String: Any]] else { return }
            self.notifications.otherActiveNotifs = rows.compactMap { dict in
                guard let nk = dict["nk"] as? String else { return nil }
                let pkg = (dict["pkg"] as? String) ?? ""
                let appHash = UInt16(truncatingIfNeeded: (dict["h"] as? Int64) ?? Int64(CborCodec.appHash16(pkg)))
                let appLabel = (dict["app"] as? String) ?? pkg
                let title = (dict["t"] as? String) ?? ""
                let body = (dict["b"] as? String) ?? ""
                let tsSec = (dict["ts"] as? Int64) ?? Int64(Date().timeIntervalSince1970)
                let sender = (dict["sn"] as? String) ?? title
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
                    canReply: false,
                    canMarkRead: false,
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
            notifications.activeCall = nil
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

    func setTopAppLimit(_ limit: Int) {
        let clamped = min(12, max(1, limit))
        guard clamped != appList.topAppLimit else { return }
        appList.topAppLimit = clamped
        defaults.set(clamped, forKey: Keys.topAppLimit)
        syncPhoneNotifSettings()
    }

    func setTopAppsNotifEnabled(_ enabled: Bool) {
        guard enabled != appList.isTopAppsNotifEnabled else { return }
        appList.isTopAppsNotifEnabled = enabled
        defaults.set(enabled, forKey: Keys.topAppsNotifEnabled)
        syncPhoneNotifSettings()
    }

    func pinAppNotifications(pkg: String, allow: Bool) {
        guard !pkg.isEmpty else { return }
        ble.writeNotifCommand(opcode: 0x05, body: [
            "h": Int(CborCodec.appHash16(pkg)),
            "pkg": pkg,
            "pin": allow,
        ])
        appendLog("notifications \(allow ? "allowed" : "unpinned") for \(pkg)")
    }

    func syncInstalledApps(force: Bool = false) {
        guard link.isGattConnected, !appList.isSyncingInstalledApps else { return }
        appList.isSyncingInstalledApps = true
        let lastVersion = force ? nil : appList.installedAppsVersion
        let ep = endpoint
        let port = phoneHttpPort
        let fetcher = makeL2capFetcher()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.appList.isSyncingInstalledApps = false }
            var activePort = port
            if activePort <= 0, let info = await self.requestImagePort(), info.port > 0 {
                activePort = info.port
                self.phoneHttpPort = info.port
            }
            let result = await SpotlightAppIndexer.fetchAppList(
                lastVersion: lastVersion,
                endpoint: self.endpoint,
                httpPort: activePort,
                l2capFetcher: fetcher
            )
            guard self.link.isGattConnected else { return }
            switch result {
            case .updated(let version, let apps):
                self.appList.installedAppsVersion = version
                self.appList.phoneInstalledApps = apps
                let installedHashes = Set(apps.map { CborCodec.appHash16($0.pkg) })
                IconCache.shared.pruneStale(activeHashes: installedHashes)
                self.appendLog("spotlight · fetched \(apps.count) phone apps (v=\(version))")
                if self.isSpotlightAppsEnabled {
                    SpotlightAppIndexer.shared.sync(apps: apps, deviceName: self.device.deviceName ?? "Android")
                }
            case .unchanged:
                self.appendLog("spotlight · phone app list unchanged")
                if self.isSpotlightAppsEnabled && !self.appList.phoneInstalledApps.isEmpty {
                    SpotlightAppIndexer.shared.sync(apps: self.appList.phoneInstalledApps, deviceName: self.device.deviceName ?? "Android")
                }
            case .failed:
                self.appendLog("spotlight · failed to fetch /app/list (port=\(port))")
            }
        }
    }

    func sound(forPkg pkg: String) -> NotifSound {
        guard let raw = notifications.appSounds[pkg], let val = NotifSound(rawValue: raw) else {
            return .default
        }
        return val
    }

    func setSound(_ sound: NotifSound, forPkg pkg: String) {
        notifications.appSounds[pkg] = sound.rawValue
        defaults.set(notifications.appSounds, forKey: Keys.appSounds)
    }

    func refreshTopApps() {
        ble.writeNotifCommand(opcode: 0x03)
        ble.readNotifConfig()
    }

    func resetTopAppStats(_ app: TopAppInfo) {
        guard link.isGattConnected else { return }
        appList.topApps.removeAll { $0.hash == app.hash }
        if notifications.notifFilterAppHash == app.hash {
            notifications.notifFilterAppHash = nil
        }
        ble.writeNotifCommand(opcode: 0x04, body: ["h": Int(app.hash)])
    }

    func requestPhonePermissions() {
        ble.writeNotifCommand(opcode: 0x14)
        appendLog("requested phone notification/usage permissions")
    }

    func replyToNotif(notifKey: String, text: String) {
        ble.writeNotifCommand(opcode: 0x10, body: ["nk": notifKey, "text": text])
        if let idx = notifications.notifHistory.firstIndex(where: { $0.notifKey == notifKey }) {
            notifications.notifHistory[idx].replied = true
            persistNotifHistory()
        }
        appendLog("replied to notification on phone")
    }

    func removeNotifLocally(notifKey: String) {
        let before = notifications.notifHistory.count
        notifications.notifHistory.removeAll { $0.notifKey == notifKey }
        if notifications.notifHistory.count != before {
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
        let target = pkg ?? notifications.notifHistory.first { $0.notifKey == notifKey }?.pkg
        guard let target, MirrorTarget.isValidPackageName(target) else { return }
        appendLog("notification tap · open \(target) in single-app mirror")
        device.mirrorWindowRequest?(MirrorWindowRequest(open: true, targetPackage: target))
    }

    func clearNotifHistory() {
        notifications.notifHistory.removeAll()
        persistNotifHistory()
        clearMenuBarNotifications()
    }

    func clearMenuBarNotifications() {
        notifications.menuBarNotificationTask?.cancel()
        notifications.menuBarNotificationTask = nil
        notifications.menuBarNotificationCount = 0
    }

}
