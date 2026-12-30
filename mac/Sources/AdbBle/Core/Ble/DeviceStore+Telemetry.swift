import AdbBleControl
import AppKit
import Foundation

extension DeviceStore {
    // MARK: - GATT Telemetry
    func applyTelemetry(_ telemetry: DeviceTelemetry, at date: Date = Date()) {
        batteryTrend.record(pct: telemetry.batteryPct, isCharging: telemetry.isCharging, at: date)
        batteryPct = telemetry.batteryPct
        isCharging = telemetry.isCharging
        ringerMode = telemetry.ringerMode
        if let dndFilter = telemetry.dndFilter {
            notifications.phoneDndFilter = dndFilter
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
            onDemand.maybeAutoUpdatePhoneApp()
        }
        // CB07 is always subscribed, so the gate's hold state is known even
        // when notification forwarding (the other screen-state source) is off.
        let previousTarget = appList.mirrorTargetPackage
        if let screenOn = telemetry.isScreenOn {
            clipboard.updatePhoneScreenState(screenOn)
        }
        if let locked = telemetry.isLocked {
            notifications.isPhoneLocked = locked
            notifications.phoneLockStateKnown = true
        }
        // Whole-map payload: absence means the phone reports unknown
        // (no Usage Access), so clear rather than keep a stale app.
        notifications.phoneForegroundApp = telemetry.foregroundApp
        notifications.phonePreviousApp = telemetry.previousApp
        let usedChanged = appList.phoneTopUsedApps != telemetry.topUsedApps
        if usedChanged {
            appList.phoneTopUsedApps = telemetry.topUsedApps
        }
        if usedChanged || appList.mirrorTargetPackage != previousTarget {
            appList.prefetchMirrorAppIcons()
        }
        if notifications.isClearingNotifications && telemetry.notificationCount == 0 {
            notifications.isClearingNotifications = false
            appendLog("phone notifications cleared")
        }
    }

    /// Clears notifications through the phone's NotificationListenerService over GATT;
    /// updated count arrives automatically via CB07 telemetry.
    func clearNotifications() {
        guard link.isGattConnected, !notifications.isClearingNotifications else { return }
        guard notifications.phoneNotifPermGranted else {
            errorText = "Enable Notification Access on the phone to clear notifications"
            appendLog("clear notifications unavailable · notification access is off")
            return
        }

        notifications.isClearingNotifications = true
        errorText = nil
        notifications.clearNotifHistory()
        appendLog("clearing phone notifications…")
        ble.writeNotifCommand(opcode: 0x15)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, self.notifications.isClearingNotifications else { return }
            self.notifications.isClearingNotifications = false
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
        notifications.phoneDndFilter = 1
        notificationCount = 0
        notifications.phoneScreenStateKnown = false
        notifications.phoneLockStateKnown = false
        notifications.isPhoneLocked = false
        notifications.phoneForegroundApp = nil
        notifications.phonePreviousApp = nil
        appList.phoneTopUsedApps = []
    }
}
