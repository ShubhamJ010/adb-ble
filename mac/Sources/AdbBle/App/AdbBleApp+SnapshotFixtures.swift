import AppKit
import Foundation

#if DEBUG
/// Snapshot fixtures: fill a model with a fake link so the menu bar can be
/// rendered for screenshots without a phone (`takeSnapshot`).
extension AppModel {
    func configureMockState(name: String = "Pixel 8 Pro", ip: String = "192.168.1.80", hasAdb: Bool = false) {
        self.link.bluetoothState = .poweredOn
        self.device.deviceName = name
        let ep = Endpoint(ip: ip, port: hasAdb ? 41929 : 0)
        self.settings.endpoint = ep
        self.link.isGattConnected = true
        self.device.isAdbConnected = hasAdb
        self.device.adbState = hasAdb ? .active(ep) : .ready(ip: ip)
        self.device.batteryPct = 85
        self.device.isCharging = true
        self.device.ringerMode = .normal
        self.device.notificationCount = 3
        self.device.lastSync = Date()
        self.device.phoneAppVersionCode = SetupConfig.bundledAppVersionCode
        self.device.phoneAppVersionName = SetupConfig.bundledAppVersionName
        self.device.phoneAppBuild = "b578a7d"
        self.device.phonePermissions = ["bt": true, "notif": true, "usage": true, "shizuku": true]
        self.appList.topApps = [
            TopAppInfo(hash: CborCodec.appHash16("com.whatsapp"), pkg: "com.whatsapp", label: "WhatsApp", versionCode: 1, foregroundMinutes: 142, interactions: 24, score: 120, enabled: true, pinned: true),
            TopAppInfo(hash: CborCodec.appHash16("org.telegram.messenger"), pkg: "org.telegram.messenger", label: "Telegram", versionCode: 1, foregroundMinutes: 88, interactions: 14, score: 70, enabled: true, pinned: false),
            TopAppInfo(hash: CborCodec.appHash16("com.instagram.android"), pkg: "com.instagram.android", label: "Instagram", versionCode: 1, foregroundMinutes: 64, interactions: 8, score: 40, enabled: true, pinned: false),
        ]
        self.notifications.notifHistory = [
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
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let texts = [
            "https://developer.apple.com/design/human-interface-guidelines/",
            "Meeting moved to 4:30 — see you in the studio",
            "adb connect 192.168.1.80:41929",
            "The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs.",
            "adb-ble makes an Android phone act like a dumb peripheral over BLE",
            "Koibuchi Momona",
        ]
        let imageSpecs = mockImageSpecs(now: now)
        clipboard.clipFeedImages = imageSpecs.map { spec in
            mockFeedImage(
                sha: spec.sha, fileName: spec.fileName, date: spec.date,
                dimensions: spec.dimensions, byteCount: spec.byteCount, tint: spec.tint
            )
        }
        var records = mockTextRecords(texts: texts, nowMs: nowMs)
        records += mockImageRecords(imageSpecs: imageSpecs, firstID: texts.count + 1)
        clipStore.seedRecords(records)
        clipboard.publishClipboardState()
    }

    private func mockTextRecords(texts: [String], nowMs: Int64) -> [MacClipRecord] {
        var records: [MacClipRecord] = []
        for (index, text) in texts.enumerated() {
            let ts = nowMs - Int64(index) * 90_000 - 30_000
            let subtype = ClipTextClassifier.subtype(text)
            records.append(MacClipRecord(
                id: Int64(index + 1), seq: 0, sourceDeviceID: ClipConstants.localDeviceID,
                remoteSeq: nil, dedupeKey: "t:" + ClipTextClassifier.sha256Hex(text),
                kind: subtype == ClipSubtype.url ? ClipKind.link : ClipKind.text,
                contentSubtype: subtype, origin: ClipOrigin.phoneCopy,
                firstCopiedAtMs: ts, lastCopiedAtMs: ts, copyCount: 1,
                textBody: text, previewText: ClipTextClassifier.preview(text), mimeType: nil,
                byteSize: Int64(text.utf8.count), fileName: nil, displayName: nil,
                width: 0, height: 0, sourceApp: nil,
                isSensitive: ClipTextClassifier.isSensitive(text, subtype: subtype),
                isPinned: false, linkTitle: nil, localImagePath: nil
            ))
        }
        return records
    }

    private func mockImageRecords(
        imageSpecs: [(sha: String, fileName: String, date: Date, dimensions: CGSize, byteCount: Int, tint: NSColor)],
        firstID: Int
    ) -> [MacClipRecord] {
        var records: [MacClipRecord] = []
        for (offset, spec) in imageSpecs.enumerated() {
            let ts = Int64(spec.date.timeIntervalSince1970 * 1000)
            let ext = URL(fileURLWithPath: spec.fileName).pathExtension.lowercased()
            records.append(MacClipRecord(
                id: Int64(firstID + offset), seq: 0, sourceDeviceID: ClipConstants.localDeviceID,
                remoteSeq: nil, dedupeKey: "i:\(spec.sha)", kind: ClipKind.image,
                contentSubtype: ClipSubtype.plain, origin: ClipOrigin.phoneCopy,
                firstCopiedAtMs: ts, lastCopiedAtMs: ts, copyCount: 1, textBody: nil,
                previewText: spec.fileName, mimeType: ext == "jpg" ? "image/jpeg" : "image/png",
                byteSize: Int64(spec.byteCount), fileName: spec.fileName,
                displayName: spec.fileName, width: Int(spec.dimensions.width),
                height: Int(spec.dimensions.height), sourceApp: nil, isSensitive: false,
                isPinned: false, linkTitle: nil, localImagePath: "/tmp/\(spec.fileName)"
            ))
        }
        return records
    }

    private func mockImageSpecs(now: Date) -> [(sha: String, fileName: String, date: Date, dimensions: CGSize, byteCount: Int, tint: NSColor)] {
        return [
            (
                String(repeating: "a", count: 64),
                "Snapzy_2026-12-21_17-57-22_532.png",
                now.addingTimeInterval(-45),
                CGSize(width: 1440, height: 3120),
                1_820_000,
                .systemTeal
            ),
            (
                String(repeating: "b", count: 64),
                "IMG_2041.jpg",
                now.addingTimeInterval(-240),
                CGSize(width: 3024, height: 4032),
                3_400_000,
                .systemIndigo
            ),
        ]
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
#endif
