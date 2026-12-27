import AppKit
import Foundation
import SwiftUI

extension AppModel {
    // MARK: - Phone Notification Forwarding Commands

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

    func isOtherActiveNotif(_ notifKey: String) -> Bool {
        !notifHistory.contains { $0.notifKey == notifKey }
            && otherActiveNotifs.contains { $0.notifKey == notifKey }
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

    /// One-shot lazy fetch of currently active non-top notifications (muted, view-only, in-memory only).
    func fetchOtherActiveNotifs() {
        guard isGattConnected else {
            clearOtherActiveNotifs()
            return
        }
        otherNotifsTask?.cancel()
        isLoadingOtherNotifs = true
        let ep = endpoint
        let port = phoneHttpPort
        let fetcher = makeL2capFetcher()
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
            activeCall = nil
            mediaState = nil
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
        guard clamped != topAppLimit else { return }
        topAppLimit = clamped
        defaults.set(clamped, forKey: Keys.topAppLimit)
        syncPhoneNotifSettings()
    }

    func setTopAppsNotifEnabled(_ enabled: Bool) {
        guard enabled != isTopAppsNotifEnabled else { return }
        isTopAppsNotifEnabled = enabled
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
        guard isGattConnected, !isSyncingInstalledApps else { return }
        isSyncingInstalledApps = true
        let lastVersion = force ? nil : installedAppsVersion
        let ep = endpoint
        let port = phoneHttpPort
        let fetcher = makeL2capFetcher()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isSyncingInstalledApps = false }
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
            guard self.isGattConnected else { return }
            switch result {
            case .updated(let version, let apps):
                self.installedAppsVersion = version
                self.phoneInstalledApps = apps
                let installedHashes = Set(apps.map { CborCodec.appHash16($0.pkg) })
                IconCache.shared.pruneStale(activeHashes: installedHashes)
                self.appendLog("spotlight · fetched \(apps.count) phone apps (v=\(version))")
                if self.isSpotlightAppsEnabled {
                    SpotlightAppIndexer.shared.sync(apps: apps, deviceName: self.deviceName ?? "Android")
                }
            case .unchanged:
                self.appendLog("spotlight · phone app list unchanged")
                if self.isSpotlightAppsEnabled && !self.phoneInstalledApps.isEmpty {
                    SpotlightAppIndexer.shared.sync(apps: self.phoneInstalledApps, deviceName: self.deviceName ?? "Android")
                }
            case .failed:
                self.appendLog("spotlight · failed to fetch /app/list (port=\(port))")
            }
        }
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

    func refreshTopApps() {
        ble.writeNotifCommand(opcode: 0x03)
        ble.readNotifConfig()
    }

    func resetTopAppStats(_ app: TopAppInfo) {
        guard isGattConnected else { return }
        topApps.removeAll { $0.hash == app.hash }
        if notifFilterAppHash == app.hash {
            notifFilterAppHash = nil
        }
        ble.writeNotifCommand(opcode: 0x04, body: ["h": Int(app.hash)])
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

    private func removeNotifLocally(notifKey: String) {
        let before = notifHistory.count
        notifHistory.removeAll { $0.notifKey == notifKey }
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
        let target = pkg ?? notifHistory.first { $0.notifKey == notifKey }?.pkg
        guard let target, MirrorTarget.isValidPackageName(target) else { return }
        appendLog("notification tap · open \(target) in single-app mirror")
        mirrorWindowRequest?(MirrorWindowRequest(open: true, targetPackage: target))
    }

    func clearNotifHistory() {
        notifHistory.removeAll()
        persistNotifHistory()
        clearMenuBarNotifications()
    }

    func clearMenuBarNotifications() {
        menuBarNotificationTask?.cancel()
        menuBarNotificationTask = nil
        menuBarNotificationCount = 0
    }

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

    func syncPhoneNotifSettings() {
        ble.writeNotifCommand(opcode: 0x06, body: [
            "forwarding": isNotifForwardEnabled,
            "screenGate": isScreenGateEnabled,
            "dndSync": isDndSyncEnabled,
            "maxApps": isTopAppsNotifEnabled ? topAppLimit : 0,
            "clipRetentionHours": clipRetentionHours,
            "autoCopySharedImage": isAutoCopySharedImageEnabled,
        ])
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
        if let uPerm = dict["usagePerm"] as? Bool { phoneUsagePermGranted = uPerm }
        if let nPerm = dict["notifPerm"] as? Bool { phoneNotifPermGranted = nPerm }
        if let dnd = (dict["dnd"] as? Int64).map(Int.init) { phoneDndFilter = dnd }
        if let rawRetention = (dict["clipRetentionHours"] as? Int64).map(Int.init) {
            let hours = MacClipStore.clampRetention(rawRetention)
            if hours != clipRetentionHours {
                clipRetentionHours = hours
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
            topApps = parsed.sorted { $0.pinned && !$1.pinned }

            let activeHashes = phoneInstalledApps.isEmpty
                ? Set(topApps.map(\.hash))
                : Set(phoneInstalledApps.map { CborCodec.appHash16($0.pkg) })
            IconCache.shared.pruneStale(activeHashes: activeHashes)

            // Prefetch missing/outdated icons in a single /app/icons sprite bundle when on Wi-Fi (or L2CAP fallback)
            let batchInput = topApps.map { ($0.pkg, $0.hash, $0.label, $0.versionCode) }
            IconCache.shared.prefetchBatch(
                apps: batchInput,
                endpoint: endpoint,
                httpPort: phoneHttpPort,
                l2capFetcher: makeL2capFetcher()
            ) { [weak self] in
                self?.iconCacheEpoch += 1
            }
        }
    }

    func handlePhoneNotif(_ dict: [String: Any]) {
        guard isNotifForwardEnabled else { return }
        guard let nk = dict["nk"] as? String else { return }
        let pkg = (dict["pkg"] as? String) ?? ""
        let appHash = UInt16(truncatingIfNeeded: (dict["h"] as? Int64) ?? Int64(CborCodec.appHash16(pkg)))
        let appLabel = (dict["app"] as? String) ?? topApps.first(where: { $0.hash == appHash })?.label ?? pkg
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
            endpoint: endpoint,
            httpPort: phoneHttpPort,
            l2capFetcher: makeL2capFetcher()
        )
    }

    func handlePhoneNotifDelta(_ dict: [String: Any]) {
        guard isNotifForwardEnabled, let nk = dict["nk"] as? String else { return }
        guard let idx = notifHistory.firstIndex(where: { $0.notifKey == nk }) else { return }
        if let t = dict["t"] as? String { notifHistory[idx].title = t }
        if let b = dict["b"] as? String { notifHistory[idx].body = b }
        persistNotifHistory()

        let updated = notifHistory[idx]
        let ver = topApps.first(where: { $0.hash == updated.appHash })?.versionCode ?? 0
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

    #if DEBUG
    /// Settings preview stub (debug builds only): drives the exact
    /// `activeCall` seam a real BLE call uses, so the pill/Live Activity,
    /// morph, and Accept/Decline all run for real — locally only.
    func simulateCall(state: String) {
        Self.writeStubCallArt() // before activeCall: sync reads artExists synchronously
        isStubCall = true
        activeCall = PhoneCallState(
            state: state,
            name: "Alex Carter",
            number: "+1 (415) 555-0132",
            contactHash: "stub-avatar",
            notifKey: "stub-call"
        )
    }

    /// Procedural caller art for the stub: random gradient + soft circles +
    /// initials, written where the widget extension reads call photos.
    /// shortcut: pre-27.3 (no Live Activity) skips art; pill shows initials.
    private static func writeStubCallArt() {
        guard #available(macOS 27.3, *),
              let fileName = LiveActivityArt.fileName(hash: "stub-avatar")
        else { return }
        let size = 96 // docs: image asset ≤ smallest presentation (compact ~37pt@3x)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        bitmap.size = NSSize(width: size, height: size)
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context

        // Curated palette: fully random hues land in muddy olive/grey often.
        let palette: [(CGFloat, CGFloat)] = [
            (0.58, 0.50), (0.35, 0.55), (0.78, 0.45), (0.03, 0.60), (0.48, 0.50), (0.88, 0.45),
        ]
        let (hue, saturation) = palette.randomElement() ?? palette[0]
        let gradient = NSGradient(colors: [
            NSColor(calibratedHue: hue, saturation: saturation, brightness: 0.62, alpha: 1),
            NSColor(calibratedHue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: saturation, brightness: 0.36, alpha: 1),
        ])
        gradient?.draw(in: NSRect(x: 0, y: 0, width: size, height: size), angle: 45)
        NSColor.white.withAlphaComponent(0.14).setFill()
        for _ in 0..<5 {
            NSBezierPath(ovalIn: NSRect(
                x: .random(in: -40...CGFloat(size)),
                y: .random(in: -40...CGFloat(size)),
                width: .random(in: 50...130), height: .random(in: 50...130))).fill()
        }
        let initials = "AC" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 38, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let textSize = initials.size(withAttributes: attrs)
        initials.draw(at: NSPoint(x: (CGFloat(size) - textSize.width) / 2, y: (CGFloat(size) - textSize.height) / 2), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
        let directory = LiveActivityArt.widgetContainerData()
            .appendingPathComponent("Library/Application Support/\(LiveActivityArt.directoryName)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? png.write(to: directory.appendingPathComponent(fileName), options: .atomic)
    }

    func endStubCall() {
        guard isStubCall else { return }
        isStubCall = false
        activeCall = nil
    }
    #endif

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
    func loadMirrorAppIcon(package: String) async -> NSImage? {
        let hash = CborCodec.appHash16(package)
        if let cached = IconCache.shared.cachedAppIconImage(for: hash) {
            if isSpotlightAppsEnabled,
               let installed = phoneInstalledApps.first(where: { $0.pkg == package }) {
                SpotlightAppIndexer.shared.updateIcon(for: installed, deviceName: deviceName ?? "Android")
            }
            return cached
        }
        let label = phoneInstalledApps.first(where: { $0.pkg == package })?.label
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
        var apps = phoneTopUsedApps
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
            if fetched { self?.iconCacheEpoch += 1 }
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

        let ep = endpoint
        let port = phoneHttpPort
        let fetcher = makeL2capFetcher()
        let label = topApps.first(where: { $0.hash == appHash })?.label ?? pkg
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
                self.iconCacheEpoch += 1
            }
            if fetchedArt != nil, self.mediaState?.artHash == nextState.artHash, self.isPhoneNowPlayingBridgeEnabled {
                MacNowPlayingBridge.shared.update(media: self.mediaState)
            }
        }
    }

    func persistNotifHistory() {
        // Encoding 100 entries on the main actor stalls the UI during notif bursts;
        // coalesce rapid updates and encode off the main thread.
        persistNotifWork?.cancel()
        let snapshot = notifHistory
        let defaults = self.defaults
        let work = DispatchWorkItem {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            defaults.set(data, forKey: Keys.notifHistory)
        }
        persistNotifWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.75, execute: work)
    }

    /// Toggles link-specific notifications with rich domain and "Open Link" button.
    func setLinkNotify(_ enabled: Bool) {
        guard enabled != isLinkNotifyEnabled else { return }
        isLinkNotifyEnabled = enabled
        if enabled {
            MacNotificationHub.shared.requestAuthorization()
        }
        applySmartSyncState()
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
            self.lastSync = Date()
            self.notifyClipNotification(trimmed, source: "Phone")
            let preview = trimmed.count > 25 ? String(trimmed.prefix(25)) + "…" : trimmed
            self.appendLog("synced from phone on wake: \"\(preview)\"")
        }
    }

    func handleSystemWake(_ reason: String) {
        // Socket heal is not BLE-gated: it must run even when no live link
        // is wanted, or a vanished `control.sock` stays missing.
        ensureControlServer()
        guard wantsLiveLink else { return }
        // Sleep stopped the Mac share; wake restarts it when still wanted
        // (the isGattConnected early return below would otherwise skip it).
        syncMacShare()
        if isGattConnected {
            cancelReconnect()
            backoffStep = 0
            smartLinkPhase = .connected
            triggerDueFolderSyncs(reason: "wake")
            return
        }
        // An in-flight probe owns the retry. Cancelling it here would invalidate
        // its generation and leave the session with no scheduled probe.
        guard !ble.isProbing else { return }
        cancelReconnect()
        backoffStep = 0
        smartLinkPhase = .reconnecting
        appendLog("smart link: \(reason) · quick probe")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.wantsLiveLink else { return }
            if self.isGattConnected {
                self.smartLinkPhase = .connected
                self.nextReconnectAt = nil
                return
            }
            self.beginLinkSession(reason: reason)
        }
    }

    func observeSystemWake() {
        let center = NSWorkspace.shared.notificationCenter
        // A mount across sleep would answer Finder with a dead Wi-Fi route.
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.stopCaffeinate(reason: "Mac sleep")
                self?.unmountStorage(notifyPhone: false)
                self?.stopMacShare()
            }
        }
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.stopCaffeinate(reason: "display sleep") }
        }
        center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.stopCaffeinate(reason: "session inactive") }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.stopCaffeinate(reason: "screen locked")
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
