import AppKit
import Foundation
import SwiftUI

extension AppListStore {
    struct MirroredAppEntry: Identifiable, Equatable {
        let package: String
        let label: String
        let count: Int
        let isPinned: Bool
        var id: String { package }
    }

    func setTopAppLimit(_ limit: Int) {
        let clamped = min(12, max(1, limit))
        guard clamped != topAppLimit else { return }
        topAppLimit = clamped
        defaults.set(clamped, forKey: Keys.topAppLimit)
        dependencies?.syncPhoneNotifSettings()
    }

    func setTopAppsNotifEnabled(_ enabled: Bool) {
        guard enabled != isTopAppsNotifEnabled else { return }
        isTopAppsNotifEnabled = enabled
        defaults.set(enabled, forKey: Keys.topAppsNotifEnabled)
        dependencies?.syncPhoneNotifSettings()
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
        guard link.isGattConnected, !isSyncingInstalledApps else { return }
        isSyncingInstalledApps = true
        let lastVersion = force ? nil : installedAppsVersion
        let ep = endpoint
        let port = phoneHttpPort
        let fetcher = ble.makeL2capFetcher()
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
            guard self.link.isGattConnected else { return }
            switch result {
            case .updated(let version, let apps):
                self.installedAppsVersion = version
                self.phoneInstalledApps = apps
                let installedHashes = Set(apps.map { CborCodec.appHash16($0.pkg) })
                IconCache.shared.pruneStale(activeHashes: installedHashes)
                self.appendLog("spotlight · fetched \(apps.count) phone apps (v=\(version))")
                if self.isSpotlightAppsEnabled {
                    SpotlightAppIndexer.shared.sync(apps: apps, deviceName: self.device.deviceName ?? "Android")
                }
            case .unchanged:
                self.appendLog("spotlight · phone app list unchanged")
                if self.isSpotlightAppsEnabled && !self.phoneInstalledApps.isEmpty {
                    SpotlightAppIndexer.shared.sync(apps: self.phoneInstalledApps, deviceName: self.device.deviceName ?? "Android")
                }
            case .failed:
                self.appendLog("spotlight · failed to fetch /app/list (port=\(port))")
            }
        }
    }

    func refreshTopApps() {
        ble.writeNotifCommand(opcode: 0x03)
        ble.readNotifConfig()
    }

    func resetTopAppStats(_ app: TopAppInfo) {
        guard link.isGattConnected else { return }
        topApps.removeAll { $0.hash == app.hash }
        if notifications.notifFilterAppHash == app.hash {
            notifications.notifFilterAppHash = nil
        }
        ble.writeNotifCommand(opcode: 0x04, body: ["h": Int(app.hash)])
    }

    func loadMirrorAppIcon(package: String) async -> NSImage? {
        let hash = CborCodec.appHash16(package)
        if let cached = IconCache.shared.cachedAppIconImage(for: hash) {
            if isSpotlightAppsEnabled,
               let installed = phoneInstalledApps.first(where: { $0.pkg == package }) {
                SpotlightAppIndexer.shared.updateIcon(for: installed, deviceName: device.deviceName ?? "Android")
            }
            return cached
        }
        let label = phoneInstalledApps.first(where: { $0.pkg == package })?.label
            ?? mirrorTargetLabel ?? package
        let ep = endpoint
        let port = phoneHttpPort
        let fetcher = ble.makeL2capFetcher()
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
        let fetcher = ble.makeL2capFetcher()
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

    func setMirrorTopAppLimit(_ limit: Int) {
        let clamped = min(12, max(1, limit))
        guard clamped != mirrorTopAppLimit else { return }
        mirrorTopAppLimit = clamped
        defaults.set(clamped, forKey: Keys.mirrorTopAppLimit)
    }

    func recordMirrorLaunch(_ pkg: String) {
        guard !pkg.isEmpty else { return }
        mirrorLaunchCounts[pkg, default: 0] += 1
        defaults.set(mirrorLaunchCounts, forKey: Keys.mirrorLaunchCounts)
    }

    func resetMirrorAppStats(_ pkg: String) {
        guard !pkg.isEmpty else { return }
        mirrorLaunchCounts.removeValue(forKey: pkg)
        pinnedMirrorPackages.remove(pkg)
        defaults.set(mirrorLaunchCounts, forKey: Keys.mirrorLaunchCounts)
        defaults.set(Array(pinnedMirrorPackages), forKey: Keys.pinnedMirrorPackages)
    }

    func togglePinMirrorApp(_ pkg: String) {
        guard !pkg.isEmpty else { return }
        if pinnedMirrorPackages.contains(pkg) {
            pinnedMirrorPackages.remove(pkg)
        } else {
            pinnedMirrorPackages.insert(pkg)
        }
        defaults.set(Array(pinnedMirrorPackages), forKey: Keys.pinnedMirrorPackages)
    }

    /// Top mirrored apps. Pinned apps are placed first and count inside `limit`.

    func topMirroredApps(limit: Int? = nil) -> [MirroredAppEntry] {
        let cap = limit ?? mirrorTopAppLimit
        guard cap > 0 else { return [] }
        let allPackages = Set(mirrorLaunchCounts.keys).union(pinnedMirrorPackages)
        let entries = allPackages.map { pkg -> MirroredAppEntry in
            let label = phoneInstalledApps.first(where: { $0.pkg == pkg })?.label
                ?? topApps.first(where: { $0.pkg == pkg })?.label
                ?? phoneTopUsedApps.first(where: { $0.package == pkg })?.label
                ?? BatteryStatusText.shortAppName(forPackage: pkg)
            return MirroredAppEntry(
                package: pkg,
                label: label,
                count: mirrorLaunchCounts[pkg] ?? 0,
                isPinned: pinnedMirrorPackages.contains(pkg)
            )
        }
        let sorted = entries.sorted { a, b in
            if a.isPinned != b.isPinned { return a.isPinned }
            if a.count != b.count { return a.count > b.count }
            return a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
        }
        return Array(sorted.prefix(cap))
    }

    var mirrorTargetPackage: String? {
        MirrorTarget.resolve(
            foreground: dependencies?.phoneForegroundApp(),
            previous: dependencies?.phonePreviousApp())
    }
    /// Display label for the single-app mirror target (topApps, else short name).

    var mirrorTargetLabel: String? {
        mirrorTargetPackage.map(appLabel(forPackage:))
    }

    /// Human-readable label for a package, checking usage stats and notification apps first.

    func appLabel(forPackage package: String) -> String {
        phoneInstalledApps.first(where: { $0.pkg == package })?.label
            ?? phoneTopUsedApps.first(where: { $0.package == package })?.label
            ?? topApps.first(where: { $0.pkg == package })?.label
            ?? BatteryStatusText.shortAppName(forPackage: package)
    }
}
