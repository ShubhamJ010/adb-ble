import AppKit
import Foundation
import SwiftUI

extension AppModel {
    // MARK: - ADB Primary Action

    /// The next step the header ADB control offers. The button label and the
    /// action it runs both come from this value, so they cannot drift.
    enum AdbNextAction: Equatable {
        case scan
        case cancelScan
        case refresh
        case fetchEndpoint
        case connect
        case disconnect
        case waiting(String)

        var title: String {
            switch self {
            case .scan: return "Scan Phone"
            case .cancelScan: return "Cancel Scan"
            case .refresh: return "Refresh"
            case .fetchEndpoint: return "Fetch Port"
            case .connect: return "Connect"
            case .disconnect: return "Disconnect"
            case .waiting(let text): return text
            }
        }

        var isBusy: Bool {
            if case .waiting = self { return true }
            return false
        }
    }

    /// True for a few seconds after a close, while the phone's last snapshot
    /// may still name the port that is being turned off.
    var isAdbAutoConnectBlocked: Bool {
        guard let until = adbAutoConnectBlockedUntil else { return false }
        return Date() < until
    }

    func blockAdbAutoConnect(for seconds: TimeInterval = 5) {
        adbAutoConnectBlockedUntil = Date().addingTimeInterval(seconds)
    }

    var adbNextAction: AdbNextAction {
        if isAdbFetching { return .waiting("Fetching Port…") }
        if isAdbConnecting { return .waiting("Connecting…") }
        if isAdbConnected { return .disconnect }
        if isProbing { return .cancelScan }
        // Cached Wi-Fi endpoint connects without Bluetooth (ADB is
        // independent of BLE); only scan when there is nothing to try.
        if endpoint?.hasAdb == true || usableCachedAdbEndpoint != nil { return .connect }
        guard isGattConnected else { return .scan }
        if isAdbRefreshing { return .waiting("Refreshing…") }
        if adbState.isSupported { return .fetchEndpoint }
        return .refresh
    }

    func performAdbNextAction() {
        switch adbNextAction {
        case .scan: startProbe()
        case .cancelScan: cancelProbe()
        case .refresh: refreshAdb()
        case .fetchEndpoint: fetchAdbEndpoint()
        case .connect: adbConnect()
        case .disconnect: adbDisconnect()
        case .waiting: break
        }
    }

    // MARK: - ADB Monitoring & Control

    /// Starts the adb device monitor only once a connection is wanted. Keeping
    /// it off at launch keeps the adb daemon out of memory until ADB is used.
    func ensureAdbTracking() {
        guard adbTrackTask == nil else { return }
        startAdbTracking()
    }

    func stopAdbTracking() {
        adbTrackTask?.cancel()
        adbTrackTask = nil
    }

    /// Runs on app quit. The monitor is a child process and the daemon outlives
    /// its parent, so stop both when this app started ADB.
    func shutdownAdbForQuit() {
        guard adbTrackTask != nil || hasStartedAdb else { return }
        stopAdbTracking()
        hasStartedAdb = false
        adb.killServerSync()
    }

    func startAdbTracking() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let initial = await self.adb.getConnectedEndpoints()
            self.handleTrackedAdbDevices(initial)
        }
        adbTrackTask?.cancel()
        adbTrackTask = adb.trackDevices { [weak self] endpoints in
            Task { @MainActor [weak self] in
                self?.handleTrackedAdbDevices(endpoints)
            }
        }
    }

    private var phoneWifiIp: String? {
        guard let ip = endpoint?.ip, !ip.isEmpty, ip != "0.0.0.0" else { return nil }
        return ip
    }

    func handleTrackedAdbDevices(_ endpoints: [Endpoint]) {
        if let ip = phoneWifiIp, let active = endpoints.first(where: { $0.ip == ip }) {
            guard !isAdbConnected || endpoint != active else { return }
            Task { @MainActor [weak self] in
                _ = await self?.syncExternalAdbConnection(startDaemonIfNeeded: false)
            }
        } else if isAdbConnected {
            isAdbConnected = false
            endpoint = adbState.endpoint ?? phoneWifiIp.map { Endpoint(ip: $0, port: 0) }
            ble.reportAdbConnectionState(false)
            appendLog("adb disconnected")
            // If this app started the adb daemon, stop it on transport drop so
            // no idle adb server holds memory.
            stopAdbTracking()
            if hasStartedAdb {
                hasStartedAdb = false
                Task { await adb.killServer() }
            }
        }
    }

    /// Adopts an existing Mac ADB connection whose IP matches the phone's
    /// Bluetooth-reported Wi-Fi IP and monitors it with `track-devices`.
    @MainActor
    func adoptExternalAdbConnection(_ active: Endpoint) {
        let changed = !isAdbConnected || endpoint != active
        endpoint = active
        isAdbConnected = true
        isAdbConnecting = false
        isAdbHeldForScreenOn = false
        isAdbFetching = false
        errorText = nil
        ensureAdbTracking()
        if changed {
            lastSync = Date()
            ble.reportAdbConnectionState(true)
            appendLog("adb connected · \(active.address)")
        }
    }

    @MainActor
    @discardableResult
    func syncExternalAdbConnection(startDaemonIfNeeded: Bool) async -> Bool {
        guard let ip = phoneWifiIp else { return false }
        let serverWasRunning = await adb.isServerRunning()
        if !startDaemonIfNeeded && !serverWasRunning {
            return false
        }
        let attached = await adb.listDevices()
        let candidates = attached.filter { $0.isReady && Endpoint(address: $0.serial)?.ip == ip }
        let targetRecord = activeBlePairedDevice
        for device in candidates {
            guard let identity = await adb.hardwareIdentifier(serial: device.serial) else {
                errorText = "Could not verify the connected ADB device identity"
                continue
            }
            if let targetRecord {
                guard identity == targetRecord.identity else {
                    errorText = "Connected ADB device doesn't match \(targetRecord.name)"
                    continue
                }
            } else {
                guard setup.hasHardwareIdentity(identity) else {
                    errorText = "Connected ADB device doesn't match a phone saved in setup"
                    continue
                }
            }
            guard let active = Endpoint(address: device.serial) else { continue }
            adoptExternalAdbConnection(active)
            return true
        }
        if startDaemonIfNeeded,
           let nonReady = attached.first(where: { !$0.isReady && Endpoint(address: $0.serial)?.ip == ip }) {
            appendLog("adb: \(nonReady.serial) (\(nonReady.state))")
            if nonReady.needsApproval {
                errorText = "Allow Wireless debugging on phone"
            }
        }
        // Only tear down a cold daemon that this check itself started; never
        // kill a user-owned adb server that was already running.
        if !serverWasRunning && startDaemonIfNeeded && attached.isEmpty
            && !isAdbConnected && !hasStartedAdb {
            await adb.killServer()
        }
        return false
    }

    func handleAdbState(_ state: AdbState, wifiIp: String? = nil) {
        let wasRefreshing = isAdbRefreshing
        adbRefreshTimeoutWork?.cancel()
        adbRefreshTimeoutWork = nil
        isAdbRefreshing = false
        adbState = state
        if wasRefreshing {
            appendLog("adb: \(state.statusSummary.lowercased())")
        }
        switch state {
        case .active(let ep):
            endpoint = ep
            if autoConnect && !isAdbConnected && !isAdbConnecting
                && !isOnDemandAdbBusy && !isAdbAutoConnectBlocked {
                adbConnect()
                return
            }
        case .ready(let ip):
            if !isAdbConnected {
                endpoint = ip == "0.0.0.0" ? nil : Endpoint(ip: ip, port: 0)
            }
        case .noWifi:
            if !isAdbConnected {
                endpoint = nil
            }
            return
        default:
            if !isAdbConnected, let wifiIp, endpoint?.hasAdb != true {
                endpoint = Endpoint(ip: wifiIp, port: 0)
            }
        }
        if !isAdbConnected && !isAdbAutoConnectBlocked && phoneWifiIp != nil {
            Task { @MainActor [weak self] in
                _ = await self?.syncExternalAdbConnection(startDaemonIfNeeded: false)
            }
        }
    }

    func startProbe() {
        guard !isProbing else { return }
        guard bluetoothOK else {
            errorText = "Bluetooth is \(bluetoothText)"
            appendLog("probe blocked · Bluetooth \(bluetoothText)")
            return
        }

        errorText = nil
        endpoint = nil
        rssi = nil
        probeStarted = Date()
        isProbing = true
        appendLog("probe start · \(Int(timeout))s")
        ble.start(timeout: timeout)
    }

    func cancelProbe() {
        guard isProbing else { return }
        ble.stop()
        stopProbing()
        appendLog("probe cancelled")
    }

    /// Cached endpoint worth trying: usable, and matching the phone's
    /// currently known Wi-Fi IP when one is known.
    var usableCachedAdbEndpoint: Endpoint? {
        guard let cached = cachedAdbEndpoint, cached.isUsable else { return nil }
        if endpoint?.isDiscovered == true, cached.ip != endpoint?.ip { return nil }
        return cached
    }

    func adbConnect(allowRecovery: Bool = true) {
        guard !isOnDemandAdbBusy else { return }
        var usedCachedEndpoint = false
        if endpoint?.hasAdb != true, let cached = usableCachedAdbEndpoint {
            endpoint = cached
            usedCachedEndpoint = true
            appendLog("adb connect cached \(cached.address)")
        }
        guard let endpoint, endpoint.hasAdb else {
            errorText = "No endpoint yet — connect first"
            return
        }
        isAdbConnecting = true
        hasStartedAdb = true
        errorText = nil
        appendLog("adb connect \(endpoint.address)")
        Task { @MainActor in
            do {
                let output = try await adb.connect(to: endpoint)
                isAdbConnected = true
                isAdbConnecting = false
                lastSync = Date()
                ensureAdbTracking()
                ble.reportAdbConnectionState(true)
                appendLog(output.isEmpty ? "adb connected" : output)
            } catch {
                isAdbConnected = false
                isAdbConnecting = false
                self.endpoint = Endpoint(ip: endpoint.ip, port: 0)
                if usedCachedEndpoint, allowRecovery, isGattConnected, !autoConnect {
                    // Manual flow: the cached port is stale, so fetch a fresh
                    // one and connect in the same step, like Auto ADB.
                    appendLog("adb cached endpoint stale · fetching IP & port from phone…")
                    enableAdb(allowAdbRecovery: false)
                    return
                }
                if allowRecovery {
                    // Auto ADB owns the retry. In the manual flow a stale port
                    // stops with the error and returns to Fetch Port.
                    if isGattConnected && autoConnect {
                        appendLog("adb endpoint stale · refreshing IP & port from phone…")
                        enableAdb(allowAdbRecovery: false)
                        return
                    }
                    if !isGattConnected && autoConnect && !isProbing {
                        appendLog("adb endpoint stale · re-scanning phone…")
                        startProbe()
                        return
                    }
                }
                errorText = error.localizedDescription
                appendLog("adb error · \(error.localizedDescription)")
            }
        }
    }

    /// User asked ADB off. Turn off the phone's wireless debugging through
    /// Shizuku, drop the transport, and stop the Mac adb daemon so it holds no
    /// memory. Nothing reconnects until the user connects or Auto ADB is on.
    func adbDisconnect() {
        isAdbHeldForScreenOn = false
        isAdbHeldFetchOnly = false
        isAdbFetching = false
        errorText = nil
        let target = endpoint
        appendLog("adb disconnect" + (target.map { $0.hasAdb ? " \($0.address)" : "" } ?? ""))
        Task { @MainActor in
            await closeAdbSession(target, waitForGattSeconds: 0, logPrefix: "adb")
        }
    }

    /// Shared close sequence for manual `Disconnect` and on-demand cleanup.
    @MainActor
    func closeAdbSession(
        _ target: Endpoint?,
        waitForGattSeconds: TimeInterval,
        logPrefix: String
    ) async {
        blockAdbAutoConnect()
        stopAdbTracking()
        if let target, target.hasAdb {
            _ = try? await adb.disconnect(target)
        }
        // Only kill the adb daemon when no other devices remain attached, so
        // disconnecting the BLE-paired phone preserves other ADB sessions.
        let remaining = await adb.listDevices()
        let hasOtherDevices = remaining.contains { device in
            guard let target, target.hasAdb else { return true }
            return Endpoint(address: device.serial) != target
        }
        if !hasOtherDevices {
            await adb.killServer()
            hasStartedAdb = false
        }
        isAdbConnected = false
        isAdbConnecting = false
        if let target {
            endpoint = Endpoint(ip: target.ip, port: 0)
        }

        if !ble.isGattConnected && waitForGattSeconds > 0 {
            _ = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                ble.ensureAdaptiveLink(timeout: waitForGattSeconds) { continuation.resume(returning: $0) }
            }
        }
        // Start the cooldown after any GATT wait. The phone app may publish one
        // more snapshot with the old port while this close lands.
        blockAdbAutoConnect()
        let serverNote = hasOtherDevices ? "other adb devices kept" : "adb server stopped"
        if ble.isGattConnected {
            ble.reportAdbConnectionState(false)
            ble.disableAdb()
            appendLog("\(logPrefix) · disconnected · phone wireless debugging off · \(serverNote)")
        } else {
            appendLog("\(logPrefix) · disconnected · \(serverNote) · Bluetooth down so phone wireless debugging stays on")
        }
    }

    func refreshAdb() {
        guard !isAdbRefreshing else { return }
        appendLog("refreshing adb state…")
        isAdbRefreshing = true
        let timeout = DispatchWorkItem { [weak self] in
            self?.isAdbRefreshing = false
            self?.adbRefreshTimeoutWork = nil
        }
        adbRefreshTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: timeout)
        if isGattConnected {
            ble.refreshAdbState()
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let adopted = await self.syncExternalAdbConnection(startDaemonIfNeeded: true)
            if adopted || !self.isGattConnected {
                self.adbRefreshTimeoutWork?.cancel()
                self.adbRefreshTimeoutWork = nil
                self.isAdbRefreshing = false
            }
        }
    }

    /// Retries a screen-off-held ADB request once the phone screen wakes.
    /// The held step is replayed, so a fetch does not jump ahead to connect.
    func flushHeldAdbConnect() {
        guard isAdbHeldForScreenOn else { return }
        isAdbHeldForScreenOn = false
        guard isGattConnected, !isAdbConnected, !isAdbConnecting else { return }
        let fetchOnly = isAdbHeldFetchOnly
        isAdbHeldFetchOnly = false
        appendLog(fetchOnly ? "phone screen on · fetching ADB port" : "phone screen on · retrying ADB connect")
        if fetchOnly {
            fetchAdbEndpoint()
        } else {
            enableAdb()
        }
    }

    // MARK: - GATT Telemetry

    func applyTelemetry(_ telemetry: DeviceTelemetry, at date: Date = Date()) {
        batteryTrend.record(pct: telemetry.batteryPct, isCharging: telemetry.isCharging, at: date)
        batteryPct = telemetry.batteryPct
        isCharging = telemetry.isCharging
        ringerMode = telemetry.ringerMode
        if let dndFilter = telemetry.dndFilter {
            phoneDndFilter = dndFilter
        }
        notificationCount = telemetry.notificationCount
        if let name = telemetry.deviceName, !name.isEmpty {
            let chosen = ble.activePeripheralName ?? name
            deviceName = chosen
            if chosen.caseInsensitiveCompare("Android") != .orderedSame {
                setup.updateFriendlyName(chosen, forIP: endpoint?.ip)
            }
        }
        let versionChanged = telemetry.appVersionCode != nil
            && telemetry.appVersionCode != phoneAppVersionCode
        let buildChanged = telemetry.appVersionCode != nil
            && telemetry.appBuild != phoneAppBuild
        phoneAppVersionCode = telemetry.appVersionCode
        phoneAppVersionName = telemetry.appVersionName
        phoneAppBuild = telemetry.appBuild
        phonePermissions = telemetry.permissions
        if let theme = telemetry.theme, theme != phoneTheme {
            phoneTheme = theme
            theme.saveCached(to: defaults, key: Keys.phoneTheme)
        }
        if versionChanged || buildChanged {
            let buildSuffix = telemetry.appBuild.map { " [\($0)]" } ?? ""
            appendLog(
                "phone app \(telemetry.appVersionName ?? "?") (\(telemetry.appVersionCode ?? 0))\(buildSuffix)"
            )
            maybeAutoUpdatePhoneApp()
        }
        // CB07 is always subscribed, so the gate's hold state is known even
        // when notification forwarding (the other screen-state source) is off.
        let previousTarget = mirrorTargetPackage
        if let screenOn = telemetry.isScreenOn {
            updatePhoneScreenState(screenOn)
        }
        if let locked = telemetry.isLocked {
            isPhoneLocked = locked
            phoneLockStateKnown = true
        }
        // Whole-map payload: absence means the phone reports unknown
        // (no Usage Access), so clear rather than keep a stale app.
        phoneForegroundApp = telemetry.foregroundApp
        phonePreviousApp = telemetry.previousApp
        let usedChanged = phoneTopUsedApps != telemetry.topUsedApps
        if usedChanged {
            phoneTopUsedApps = telemetry.topUsedApps
        }
        if usedChanged || mirrorTargetPackage != previousTarget {
            prefetchMirrorAppIcons()
        }
        if isClearingNotifications && telemetry.notificationCount == 0 {
            isClearingNotifications = false
            appendLog("phone notifications cleared")
        }
    }

    /// Clears notifications through the phone's NotificationListenerService over GATT;
    /// updated count arrives automatically via CB07 telemetry.
    func clearNotifications() {
        guard isGattConnected, !isClearingNotifications else { return }
        guard phoneNotifPermGranted else {
            errorText = "Enable Notification Access on the phone to clear notifications"
            appendLog("clear notifications unavailable · notification access is off")
            return
        }

        isClearingNotifications = true
        errorText = nil
        clearNotifHistory()
        appendLog("clearing phone notifications…")
        ble.writeNotifCommand(opcode: 0x15)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, self.isClearingNotifications else { return }
            self.isClearingNotifications = false
            if self.notificationCount == 0 {
                self.appendLog("phone notifications cleared")
            }
        }
    }

    func resetTelemetry() {
        batteryTrend.reset()
        batteryPct = nil
        isCharging = false
        ringerMode = nil
        phoneDndFilter = 1
        notificationCount = 0
        phoneScreenStateKnown = false
        phoneLockStateKnown = false
        isPhoneLocked = false
        phoneForegroundApp = nil
        phonePreviousApp = nil
        phoneTopUsedApps = []
    }

    /// Single point of dispatch for clipboard and rich link notifications.
    /// Replaces previous notification rather than stacking.
    func notifyClipNotification(_ text: String, source: String) {
        if let url = text.singleLinkURL, isLinkNotifyEnabled {
            let preview = isLinkPreviewsEnabled
                ? LinkPreviewCache.shared.cachedPreview(for: url)
                : nil
            MacNotificationHub.shared.notifyLink(url: url, preview: preview)
            if isLinkPreviewsEnabled, case nil = preview {
                ensureLinkPreview(for: url) { [weak self] in
                    guard let self,
                          self.isLinkNotifyEnabled,
                          self.isLinkPreviewsEnabled,
                          let preview = LinkPreviewCache.shared.cachedPreview(for: url) else { return }
                    MacNotificationHub.shared.notifyLink(url: url, preview: preview)
                }
            }
        } else if isClipboardNotifyEnabled {
            MacNotificationHub.shared.notifyText(title: "From \(source)", body: text)
        }
    }
}
