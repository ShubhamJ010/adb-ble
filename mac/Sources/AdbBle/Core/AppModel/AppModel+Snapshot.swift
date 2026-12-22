import AppKit
import Foundation

/// Snapshot fixtures: fill a model with a fake link so the menu bar can be
/// rendered for screenshots without a phone (`takeSnapshot`).
extension AppModel {
    func configureMockState(name: String = "Pixel 8 Pro", ip: String = "192.168.1.80", hasAdb: Bool = false) {
        self.bluetoothState = .poweredOn
        self.deviceName = name
        let ep = Endpoint(ip: ip, port: hasAdb ? 41929 : 0)
        self.endpoint = ep
        self.isGattConnected = true
        self.isAdbConnected = hasAdb
        self.adbState = hasAdb ? .active(ep) : .ready(ip: ip)
        self.batteryPct = 85
        self.isCharging = true
        self.ringerMode = .normal
        self.notificationCount = 3
        self.lastSync = Date()
        self.phoneAppVersionCode = SetupConfig.bundledAppVersionCode
        self.phoneAppVersionName = SetupConfig.bundledAppVersionName
        self.phoneAppBuild = "b578a7d"
        self.phonePermissions = ["bt": true, "notif": true, "usage": true, "shizuku": true]
        self.topApps = [
            TopAppInfo(hash: CborCodec.appHash16("com.whatsapp"), pkg: "com.whatsapp", label: "WhatsApp", versionCode: 1, foregroundMinutes: 142, interactions: 24, score: 120, enabled: true, pinned: true),
            TopAppInfo(hash: CborCodec.appHash16("org.telegram.messenger"), pkg: "org.telegram.messenger", label: "Telegram", versionCode: 1, foregroundMinutes: 88, interactions: 14, score: 70, enabled: true, pinned: false),
            TopAppInfo(hash: CborCodec.appHash16("com.instagram.android"), pkg: "com.instagram.android", label: "Instagram", versionCode: 1, foregroundMinutes: 64, interactions: 8, score: 40, enabled: true, pinned: false),
        ]
        self.notifHistory = [
            NotifEntry(id: UUID(), notifKey: "mock1", appHash: CborCodec.appHash16("com.whatsapp"), pkg: "com.whatsapp", appLabel: "WhatsApp", title: "John", body: "Are we still on for lunch?", senderName: "John", category: "msg", priority: 2, canReply: true, canMarkRead: true, imageKey: nil, contactHash: nil, timestamp: Date().addingTimeInterval(-120)),
            NotifEntry(id: UUID(), notifKey: "mock2", appHash: CborCodec.appHash16("org.telegram.messenger"), pkg: "org.telegram.messenger", appLabel: "Telegram", title: "Design Group", body: "Uploaded new assets", senderName: "Design Group", category: "msg", priority: 1, canReply: true, canMarkRead: true, imageKey: nil, contactHash: nil, timestamp: Date().addingTimeInterval(-600)),
        ]
    }

    /// Snapshot-only paired phones for the device switcher screenshots.
    func seedMockPairedDevices() {
        let now = Date()
        setup.seedSnapshotDevices([
            SetupDeviceRecord(
                identity: "OP8T-KB2001-8F2C",
                serial: "192.168.1.80:38003",
                name: "SJ's OnePlus 8T",
                model: "OnePlus 8T",
                pairedAt: now.addingTimeInterval(-86400 * 12)
            ),
            SetupDeviceRecord(
                identity: "P9P-GZC4K-2A91",
                serial: "192.168.1.84:42117",
                name: "Pixel 9 Pro",
                model: "GEC77",
                pairedAt: now.addingTimeInterval(-86400 * 5)
            ),
            SetupDeviceRecord(
                identity: "S24-R5CX-7D40",
                serial: "192.168.1.91:39827",
                name: "Galaxy S24",
                model: "SM-S921B",
                pairedAt: now.addingTimeInterval(-86400 * 2)
            )
        ])
    }

    /// Snapshot-only feed data so the Device tab clipboard card can be rendered without Android.
    func seedMockClipboardFeed() {
        let now = Date()
        let texts = [
            "https://developer.apple.com/design/human-interface-guidelines/",
            "Meeting moved to 4:30 — see you in the studio",
            "adb connect 192.168.1.80:41929",
            "The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs.",
            "adb-ble makes an Android phone act like a dumb peripheral over BLE",
            "Koibuchi Momona",
        ]
        clipboardHistory = texts
        phoneClipboard = texts[0]
        clipHistoryStamp = now
        clipTextDates = [:]
        for (index, text) in texts.enumerated() {
            clipTextDates[text] = now.addingTimeInterval(-Double(index) * 90 - 30)
        }
        clipFeedImages = [
            mockFeedImage(
                sha: "mock-image-1",
                fileName: "Snapzy_2026-12-21_17-57-22_532.png",
                date: now.addingTimeInterval(-45),
                dimensions: CGSize(width: 1440, height: 3120),
                byteCount: 1_820_000,
                tint: .systemTeal
            ),
            mockFeedImage(
                sha: "mock-image-2",
                fileName: "IMG_2041.jpg",
                date: now.addingTimeInterval(-240),
                dimensions: CGSize(width: 3024, height: 4032),
                byteCount: 3_400_000,
                tint: .systemIndigo
            ),
        ]
        clipHistoryLimit = 10
    }

    private func mockFeedImage(
        sha: String,
        fileName: String,
        date: Date,
        dimensions: CGSize,
        byteCount: Int,
        tint: NSColor
    ) -> ClipFeedImage {
        let side: CGFloat = 120
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        let rect = NSRect(x: 0, y: 0, width: side, height: side)
        let gradient = NSGradient(
            colors: [tint, tint.blended(withFraction: 0.55, of: .black) ?? tint]
        )
        gradient?.draw(in: rect, angle: -45)
        if let symbol = NSImage(
            systemSymbolName: "photo.on.rectangle.angled",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 42, weight: .regular)
        ) {
            let symbolRect = NSRect(
                x: (side - symbol.size.width) / 2,
                y: (side - symbol.size.height) / 2,
                width: symbol.size.width,
                height: symbol.size.height
            )
            symbol.draw(
                in: symbolRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 0.85
            )
        }
        image.unlockFocus()

        return ClipFeedImage(
            id: sha,
            fileURL: URL(fileURLWithPath: "/tmp/\(fileName)"),
            thumbnail: image,
            dimensions: dimensions,
            byteCount: byteCount,
            date: date
        )
    }
}
