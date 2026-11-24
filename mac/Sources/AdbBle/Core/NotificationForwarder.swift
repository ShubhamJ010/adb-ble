import AppKit
import Foundation
import UserNotifications

/// Sound options assignable per Android app on macOS notifications.
enum NotifSound: String, CaseIterable, Codable, Identifiable {
    case `default` = "Default"
    case glass = "Glass"
    case ping = "Ping"
    case pop = "Pop"
    case submarine = "Submarine"
    case tink = "Tink"
    case none = "Silent"

    var id: String { rawValue }

    var unSound: UNNotificationSound? {
        switch self {
        case .default: return .default
        case .none: return nil
        default: return UNNotificationSound(named: UNNotificationSoundName("\(rawValue).aiff"))
        }
    }
}

/// Top-5 app entry reported by Android `UsageTracker` over CB06.
struct TopAppInfo: Identifiable, Codable, Equatable {
    let hash: UInt16
    let pkg: String
    let label: String
    let versionCode: Int64
    let foregroundMinutes: Int
    let interactions: Int
    let score: Int
    var enabled: Bool
    var pinned: Bool

    var id: UInt16 { hash }
}

/// Persisted notification history item.
struct NotifEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let notifKey: String
    let appHash: UInt16
    let pkg: String
    let appLabel: String
    var title: String
    var body: String
    let senderName: String
    let category: String
    let priority: Int
    let canReply: Bool
    let canMarkRead: Bool
    let imageKey: String?
    let contactHash: String?
    let timestamp: Date
    var replied: Bool = false
    var dismissed: Bool = false
}

struct PhoneCallState: Equatable {
    let state: String // "ringing" | "active" | "ended"
    let name: String
    let number: String?
    let contactHash: String?
    let notifKey: String?
}

struct PhoneMediaState: Equatable {
    let appHash: UInt16
    let pkg: String
    let track: String
    let artist: String
    let playing: Bool
    let posSec: Int
    let durSec: Int
    let artHash: String?

    init(
        appHash: UInt16,
        pkg: String,
        track: String,
        artist: String,
        playing: Bool,
        posSec: Int,
        durSec: Int,
        artHash: String? = nil
    ) {
        self.appHash = appHash
        self.pkg = pkg
        self.track = track
        self.artist = artist
        self.playing = playing
        self.posSec = posSec
        self.durSec = durSec
        self.artHash = artHash
    }
}

/// Delivers rich macOS banners for forwarded Android notifications with
/// cached app icons, contact photos, notification images, inline replies,
/// conversation grouping, per-app sounds, quiet hours batching, and call alerts.
final class NotificationForwarder {
    static let shared = NotificationForwarder()

    static let replyCategoryId = "ADBBLE_PHONE_REPLY_CATEGORY"
    static let genericCategoryId = "ADBBLE_PHONE_GENERIC_CATEGORY"
    static let callCategoryId = "ADBBLE_PHONE_CALL_CATEGORY"

    static let replyActionId = "ADBBLE_NOTIF_REPLY"
    static let markReadActionId = "ADBBLE_NOTIF_MARK_READ"
    static let dismissActionId = "ADBBLE_NOTIF_DISMISS"
    static let callAcceptActionId = "ADBBLE_CALL_ACCEPT"
    static let callRejectActionId = "ADBBLE_CALL_REJECT"

    // Callbacks wired by AppModel
    var onReplyAction: ((_ notifKey: String, _ text: String) -> Void)?
    var onMarkReadAction: ((_ notifKey: String) -> Void)?
    var onDismissAction: ((_ notifKey: String) -> Void)?
    var onCallAction: ((_ action: String) -> Void)?

    private var quietQueue: [(entry: NotifEntry, sound: NotifSound)] = []

    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        return UNUserNotificationCenter.current()
    }

    private init() {}

    /// Categories registered into the shared `UNUserNotificationCenter` by `ClipboardNotifier`.
    static func notificationCategories() -> Set<UNNotificationCategory> {
        let replyAction = UNTextInputNotificationAction(
            identifier: replyActionId,
            title: "Reply",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Reply on phone…"
        )
        let markReadAction = UNNotificationAction(
            identifier: markReadActionId,
            title: "Mark Read",
            options: []
        )
        let dismissAction = UNNotificationAction(
            identifier: dismissActionId,
            title: "Dismiss",
            options: [.destructive]
        )

        let replyCat = UNNotificationCategory(
            identifier: replyCategoryId,
            actions: [replyAction, markReadAction, dismissAction],
            intentIdentifiers: [],
            options: []
        )
        let genericCat = UNNotificationCategory(
            identifier: genericCategoryId,
            actions: [dismissAction],
            intentIdentifiers: [],
            options: []
        )

        let acceptCall = UNNotificationAction(
            identifier: callAcceptActionId,
            title: "Accept",
            options: [.foreground]
        )
        let rejectCall = UNNotificationAction(
            identifier: callRejectActionId,
            title: "Reject",
            options: [.destructive]
        )
        let callCat = UNNotificationCategory(
            identifier: callCategoryId,
            actions: [acceptCall, rejectCall],
            intentIdentifiers: [],
            options: []
        )
        return [replyCat, genericCat, callCat]
    }

    func handleNotificationResponse(_ response: UNNotificationResponse) -> Bool {
        let info = response.notification.request.content.userInfo
        guard let kind = info["adbbleNotifKind"] as? String else { return false }

        if kind == "call" {
            if response.actionIdentifier == Self.callAcceptActionId {
                onCallAction?("accept")
            } else if response.actionIdentifier == Self.callRejectActionId {
                onCallAction?("reject")
            }
            return true
        }

        guard kind == "phoneNotif", let nk = info["notifKey"] as? String else { return true }
        switch response.actionIdentifier {
        case Self.replyActionId:
            if let textResp = response as? UNTextInputNotificationResponse {
                let reply = textResp.userText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !reply.isEmpty {
                    onReplyAction?(nk, reply)
                }
            }
        case Self.markReadActionId:
            onMarkReadAction?(nk)
        case Self.dismissActionId:
            onDismissAction?(nk)
        default:
            break
        }
        return true
    }

    func presentNotification(
        _ entry: NotifEntry,
        sound: NotifSound,
        inQuietHours: Bool,
        appVersionCode: Int64,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)?
    ) {
        if inQuietHours && entry.priority < 3 {
            quietQueue.append((entry, sound))
            return
        }

        Task {
            var attachments: [UNNotificationAttachment] = []

            // 1. Contact photo or app icon
            if let ch = entry.contactHash,
               let contactURL = await IconCache.shared.ensureContactPhoto(
                   hash: ch, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher
               ),
               let att = makeTempAttachment(from: contactURL, id: "contact") {
                attachments.append(att)
            } else if let iconURL = await IconCache.shared.ensureAppIcon(
                pkg: entry.pkg, hash: entry.appHash, label: entry.appLabel,
                versionCode: appVersionCode, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher
            ),
            let att = makeTempAttachment(from: iconURL, id: "appIcon") {
                attachments.append(att)
            }

            // 2. Notification BigPicture image (if present)
            if let imgKey = entry.imageKey,
               let imgURL = await IconCache.shared.ensureNotifImage(
                   key: imgKey, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher
               ),
               let att = makeTempAttachment(from: imgURL, id: "notifImg") {
                attachments.append(att)
            }

            let finalAttachments = attachments
            await MainActor.run {
                self.postBanner(entry: entry, sound: sound, attachments: finalAttachments)
            }
        }
    }

    func flushQuietQueueIfNeeded(inQuietHours: Bool) {
        guard !inQuietHours, !quietQueue.isEmpty, let center else { return }
        let items = quietQueue
        quietQueue.removeAll()
        if items.count == 1 {
            let first = items[0]
            postBanner(entry: first.entry, sound: first.sound, attachments: [])
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "\(items.count) Phone Notifications"
        let apps = Array(Set(items.map(\.entry.appLabel))).prefix(3).joined(separator: ", ")
        content.subtitle = "Queued during Quiet Hours"
        content.body = "From \(apps)"
        content.sound = .default
        let req = UNNotificationRequest(identifier: "adbble-quiet-batch-\(UUID().uuidString)", content: content, trigger: nil)
        center.add(req, withCompletionHandler: nil)
    }

    func removeDelivered(notifKey: String) {
        center?.removeDeliveredNotifications(withIdentifiers: [Self.identifier(for: notifKey)])
    }

    func showCallAlert(
        _ call: PhoneCallState,
        endpoint: Endpoint?,
        httpPort: Int,
        l2capFetcher: ((String) async -> Data?)?
    ) {
        guard let center else { return }
        if call.state == "ended" {
            center.removeDeliveredNotifications(withIdentifiers: ["adbble-phone-call"])
            return
        }
        Task {
            var attachments: [UNNotificationAttachment] = []
            if let ch = call.contactHash,
               let url = await IconCache.shared.ensureContactPhoto(
                   hash: ch, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher
               ),
               let att = makeTempAttachment(from: url, id: "caller") {
                attachments.append(att)
            }
            let finalAttachments = attachments
            await MainActor.run {
                let content = UNMutableNotificationContent()
                content.title = call.state == "ringing" ? "Incoming Call" : "Ongoing Call"
                content.subtitle = call.name
                content.body = call.number ?? "Tap Accept or Reject"
                content.categoryIdentifier = Self.callCategoryId
                content.sound = call.state == "ringing" ? UNNotificationSound.defaultCritical : nil
                content.interruptionLevel = .timeSensitive
                content.attachments = finalAttachments
                content.userInfo = ["adbbleNotifKind": "call"]
                let req = UNNotificationRequest(identifier: "adbble-phone-call", content: content, trigger: nil)
                center.add(req, withCompletionHandler: nil)
            }
        }
    }

    func showLowBatteryAlert(pct: Int) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = "Phone Battery Low (\(pct)%)"
        content.body = "Plug in your phone soon to keep BLE & ADB sync active."
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        let req = UNNotificationRequest(identifier: "adbble-phone-battery", content: content, trigger: nil)
        center.add(req, withCompletionHandler: nil)
    }

    private func postBanner(entry: NotifEntry, sound: NotifSound, attachments: [UNNotificationAttachment]) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = entry.appLabel
        content.subtitle = entry.title
        content.body = entry.body.isEmpty ? entry.title : entry.body
        let senderThread = entry.senderName.isEmpty ? entry.title : entry.senderName
        content.threadIdentifier = "\(entry.appHash)-\(senderThread)"
        content.categoryIdentifier = entry.canReply ? Self.replyCategoryId : Self.genericCategoryId
        content.sound = sound.unSound
        content.attachments = attachments
        content.userInfo = [
            "adbbleNotifKind": "phoneNotif",
            "notifKey": entry.notifKey,
        ]
        if entry.priority >= 2 {
            content.interruptionLevel = .timeSensitive
        }

        let req = UNNotificationRequest(
            identifier: Self.identifier(for: entry.notifKey),
            content: content,
            trigger: nil
        )
        center.add(req, withCompletionHandler: nil)
    }

    private func makeTempAttachment(from sourceURL: URL, id: String) -> UNNotificationAttachment? {
        let ext = sourceURL.pathExtension.isEmpty ? "png" : sourceURL.pathExtension
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("adbble_att_\(id)_\(UUID().uuidString).\(ext)")
        guard (try? FileManager.default.copyItem(at: sourceURL, to: tmp)) != nil else { return nil }
        return try? UNNotificationAttachment(
            identifier: id,
            url: tmp,
            options: [UNNotificationAttachmentOptionsTypeHintKey: "public.png"]
        )
    }

    private static func identifier(for notifKey: String) -> String {
        let clean = notifKey.replacingOccurrences(of: "/", with: "_")
        return "adbble-pn-\(clean)"
    }
}
