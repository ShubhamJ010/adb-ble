import AppKit
import Foundation

extension DeviceStore {
    func setMirrorLive(_ live: Bool) {
        guard live != isMirrorLive else { return }
        isMirrorLive = live
        ble.reportMirrorState(live)
        // Native scrcpy clipboard owns sync while live (ADR-0014); BLE
        // auto-sync pauses and resumes when the mirror stops.
        ble.setMirrorClipboardPaused(live)
        appendLog(live ? "mirror live · clipboard native (BLE auto-sync paused)" : "mirror stopped · BLE clipboard auto-sync resumed")
    }

    var errorPresentation: ErrorPresentation? {
        guard let errorText = errorText, !errorText.isEmpty else { return nil }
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

    /// One step through the window size presets (-1 smaller, +1 larger).
    static func resizedMirrorSizeRaw(_ raw: String, direction: Int) -> String {
        let order = ["s", "m", "l"]
        guard let index = order.firstIndex(of: raw) else { return "m" }
        let next = min(max(index + direction, 0), order.count - 1)
        return order[next]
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

    var mirrorWindowHeight: CGFloat {
        switch mirrorSizeRaw {
        case "s": return 440
        case "l": return 660
        default: return 540
        }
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
}
