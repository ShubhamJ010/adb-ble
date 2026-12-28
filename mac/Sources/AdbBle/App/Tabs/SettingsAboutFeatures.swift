import SwiftUI

extension SettingsWindowView {
    struct AboutFeature: Identifiable {
        let id: String
        let name: String
        let transport: String
        let detail: String
    }

    static let aboutFeatures: [AboutFeature] = [
        .init(id: "adb", name: "ADB Wi-Fi", transport: "BLE",
              detail: "Resolves wireless ADB port and connects. No daemon on launch."),
        .init(id: "mirror", name: "Mirror", transport: "Wi-Fi / USB",
              detail: "Live screen, input, audio, mic, screenshots, and pocket mode via scrcpy."),
        .init(id: "notifs", name: "Notifications", transport: "BLE",
              detail: "Forwards alerts, calls, quick reply, dismiss, and Live Activities."),
        .init(id: "media", name: "Media", transport: "BLE",
              detail: "Two-way track info and controls. Android to Mac Now Playing on by default."),
        .init(id: "clip", name: "Clipboard", transport: "BLE + HTTP",
              detail: "Syncs text, links, and images. Holds Mac copies when phone screen is off."),
        .init(id: "links", name: "Link timestamps", transport: "BLE",
              detail: "Copied browser video links carry time. YouTube seeks; others show Resume m:ss."),
        .init(id: "stream", name: "Stream", transport: "BLE + LAN",
              detail: "Streams local video files (IINA, VLC, mpv, QuickTime) over Wi-Fi with resume time."),
        .init(id: "files", name: "Files & Mount", transport: "LAN HTTP",
              detail: "Mounts phone storage in Finder. Sends and receives batches via share menu."),
        .init(id: "apk", name: "APK Quick Look", transport: "BLE + Local",
              detail: "Renders APK icons and previews in Finder. Installs to phone without ADB."),
        .init(id: "cli", name: "Agent CLI", transport: "Socket",
              detail: "adbble searches and transfers phone files over the local control socket.")
    ]

    var featureTableHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("Feature")
                .frame(width: 104, alignment: .leading)
            Text("Link")
                .frame(width: 74, alignment: .leading)
            Text("What it does")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.vertical, 6)
    }

    func featureTableRow(_ item: AboutFeature) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(item.name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary.opacity(0.95))
                .frame(width: 104, alignment: .leading)
            Text(item.transport)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 74, alignment: .leading)
            Text(item.detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 7)
    }
}
