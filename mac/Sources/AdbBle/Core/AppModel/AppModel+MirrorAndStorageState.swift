import AdbBleControl
import AppKit
import CoreBluetooth
import CryptoKit
import Foundation
import Network
import Observation

extension AppModel {
    func setMirrorLive(_ live: Bool) {
        guard live != isMirrorLive else { return }
        isMirrorLive = live
        ble.reportMirrorState(live)
        // Native scrcpy clipboard owns sync while live (ADR-0014); BLE
        // auto-sync pauses and resumes when the mirror stops.
        ble.setMirrorClipboardPaused(live)
        appendLog(live ? "mirror live · clipboard native (BLE auto-sync paused)" : "mirror stopped · BLE clipboard auto-sync resumed")
    }

    struct ErrorPresentation {
        let title: String
        let detail: String
    }

    var errorPresentation: ErrorPresentation? {
        guard let errorText, !errorText.isEmpty else { return nil }
        let lower = errorText.lowercased()

        if lower.contains("daemon not running")
            || lower.contains("failed to start daemon")
            || lower.contains("adb.501.log")
            || lower.contains("cannot connect to daemon") {
            return ErrorPresentation(
                title: "ADB server could not start",
                detail: "The Mac’s ADB service is unavailable. The app is reconnecting; quit and reopen AdbBle if the issue remains."
            )
        }
        if lower.contains("no route to host")
            || lower.contains("Android wi-fi ip missing")
            || lower.contains("Android & mac")
            || lower.contains("cannot reach") {
            return ErrorPresentation(
                title: "Android is not reachable",
                detail: "Make sure Android and Mac are on the same Wi-Fi. If the Android reconnected, ask it for its ADB port again."
            )
        }
        if lower.contains("connection refused") {
            return ErrorPresentation(
                title: "Wireless ADB refused connection",
                detail: "Check Wireless debugging on the Android and try connecting again."
            )
        }
        if lower.contains("timed out") || lower.contains("did not answer") {
            return ErrorPresentation(
                title: "The Android did not respond",
                detail: "Keep the Android nearby and unlocked, then retry."
            )
        }
        if lower.contains("bluetooth") {
            return ErrorPresentation(
                title: "Bluetooth is unavailable",
                detail: "Turn on Bluetooth in macOS System Settings, then try again."
            )
        }
        return ErrorPresentation(
            title: "Something went wrong",
            detail: errorText
        )
    }

    // MARK: - Published state: Android storage mount

    var isStorageServing: Bool { isStorageMounted || isStorageHeadless }
    var usesLiveActivities: Bool {
        #if NO_LIVE_ACTIVITIES
        return false
        #else
        if #available(macOS 27.3, *) {
            return useLiveActivitiesForPills
        }
        return false
        #endif
    }

    var mirrorWindowHeight: CGFloat {
        switch mirrorSizeRaw {
        case "s": return 440
        case "l": return 660
        default: return 540
        }
    }

    /// Pocket after 15 s asleep; unpocketing wakes it.
    enum MirrorScreenshotFolder: String, CaseIterable, Identifiable {
        case system
        case desktop
        case downloads
        case custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .system: return "Screenshot folder"
            case .desktop: return "Desktop"
            case .downloads: return "Downloads"
            case .custom: return "Custom"
            }
        }
    }

    var mirrorScreenshotFolder: MirrorScreenshotFolder {
        MirrorScreenshotFolder(rawValue: mirrorScreenshotFolderRaw) ?? .system
    }

    /// Resolved screenshot folder. Missing custom folders fall back to macOS.
    var mirrorScreenshotDirectory: URL {
        switch mirrorScreenshotFolder {
        case .system:
            return MirrorSession.macScreenshotDirectory()
        case .desktop:
            return Self.existingDirectory(
                FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first)
                ?? MirrorSession.macScreenshotDirectory()
        case .downloads:
            return Self.existingDirectory(
                FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first)
                ?? MirrorSession.macScreenshotDirectory()
        case .custom:
            if let raw = mirrorScreenshotCustomPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                let expanded = (raw as NSString).expandingTildeInPath
                return Self.existingDirectory(URL(fileURLWithPath: expanded, isDirectory: true))
                    ?? MirrorSession.macScreenshotDirectory()
            }
            return MirrorSession.macScreenshotDirectory()
        }
    }

    static func existingDirectory(_ url: URL?) -> URL? {
        guard let url else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue else { return nil }
        return url
    }

    /// One step through the window size presets (-1 smaller, +1 larger).
    static func resizedMirrorSizeRaw(_ raw: String, direction: Int) -> String {
        let order = ["s", "m", "l"]
        guard let index = order.firstIndex(of: raw) else { return "m" }
        let next = min(max(index + direction, 0), order.count - 1)
        return order[next]
    }

    var isMirrorLowPower: Bool {
        switch mirrorQualityRaw {
        case "saver": return true
        case "high": return false
        default:
            guard let pct = batteryPct else { return false }
            return !isCharging && pct <= 20
        }
    }
    /// Mac Now Playing mirrored to the phone; nil = nothing to mirror.
    func linkPreview(for url: URL) -> LinkPreview? {
        _ = linkPreviewEpoch
        guard isLinkPreviewsEnabled else { return nil }
        return LinkPreviewCache.shared.memoryCachedPreview(for: url)
    }

    func ensureLinkPreview(for url: URL, onUpdate: (() -> Void)? = nil) {
        guard isLinkPreviewsEnabled else { return }
        LinkPreviewCache.shared.ensurePreview(for: url) { [weak self] in
            guard let self, self.isLinkPreviewsEnabled else { return }
            self.linkPreviewEpoch &+= 1
            onUpdate?()
        }
    }

    func prefetchLinkPreviewIfNeeded(for text: String) {
        guard isLinkPreviewsEnabled, let url = text.singleLinkURL else { return }
        ensureLinkPreview(for: url)
    }

    /// “Sync Clipboard Images” — automatically syncs images copied to clipboard between
    /// Mac and Android. Defaults to ON.
    /// Newest Mac clip waiting for the Android screen to wake. One slot only.
    var isPhoneClipHeldNow: Bool {
        isClipScreenGateEnabled && !isPhoneScreenOn
    }

    /// “Auto-Sync Screenshots” — watches Android OEM screenshot folders via MediaStore
    /// and syncs newly captured screenshots without tapping Copy. Off by default.
    var wantsLiveLink: Bool {
        isSmartAutoSync || isClipboardNotifyEnabled || isLinkNotifyEnabled || isNotifForwardEnabled || autoGattConnect
    }

    // MARK: - Published state: Android Notification Forwarding (CB06)

    struct MirroredAppEntry: Identifiable, Equatable {
        let package: String
        let label: String
        let count: Int
        let isPinned: Bool
        var id: String { package }
    }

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
            foreground: phoneForegroundApp,
            previous: phonePreviousApp)
    }
    /// Display label for the single-app mirror target (topApps, else short name).
    var mirrorTargetLabel: String? {
        mirrorTargetPackage.map(appLabel(forPackage:))
    }

    /// Human-readable label for a package, checking usage stats and notification apps first.
    func appLabel(forPackage package: String) -> String {
        phoneTopUsedApps.first(where: { $0.package == package })?.label
            ?? topApps.first(where: { $0.pkg == package })?.label
            ?? BatteryStatusText.shortAppName(forPackage: package)
    }
    var isPhoneDndOn: Bool {
        phoneDndFilter == 2 || phoneDndFilter == 3 || phoneDndFilter == 4
    }
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLogin.set(enabled)
            launchAtLogin = LaunchAtLogin.isEnabled
            appendLog("login item \(launchAtLogin ? "on" : "off")")
        } catch {
            launchAtLogin = LaunchAtLogin.isEnabled
            errorText = "Login item: \(error.localizedDescription)"
            appendLog("login item error · \(error.localizedDescription)")
        }
    }

    // MARK: - Handshake Results

}
