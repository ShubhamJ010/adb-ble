import AppKit
import Foundation
import UserNotifications

/// Once-resume continuation box for `valueWithin`'s deadline race: the
/// first of {task finishes, deadline fires, caller cancelled} wins.
private final class OnceResumeBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<(value: T?, timedOut: Bool), Never>?

    func set(_ cont: CheckedContinuation<(value: T?, timedOut: Bool), Never>) {
        lock.lock()
        self.cont = cont
        lock.unlock()
    }

    func resume(_ outcome: (value: T?, timedOut: Bool)) {
        lock.lock()
        let cont = self.cont
        self.cont = nil
        lock.unlock()
        cont?.resume(returning: outcome)
    }
}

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
    var state: String // "ringing" | "active" | "ended"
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

    static let replyActionId = "ADBBLE_NOTIF_REPLY"
    static let markReadActionId = "ADBBLE_NOTIF_MARK_READ"
    static let dismissActionId = "ADBBLE_NOTIF_DISMISS"

    // Callbacks wired by AppModel
    var onReplyAction: ((_ notifKey: String, _ text: String) -> Void)?
    var onMarkReadAction: ((_ notifKey: String) -> Void)?
    var onDismissAction: ((_ notifKey: String) -> Void)?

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

        return [replyCat, genericCat]
    }

    func handleNotificationResponse(_ response: UNNotificationResponse) -> Bool {
        let info = response.notification.request.content.userInfo
        guard let kind = info["adbbleNotifKind"] as? String else { return false }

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
            let startedAt = Date()
            // Primary (contact photo, else app icon) and BigPicture fetch in parallel.
            let primaryTask = Task<(url: URL, id: String)?, Never> {
                if let ch = entry.contactHash,
                   let url = await IconCache.shared.ensureContactPhoto(
                       hash: ch, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher
                   ) {
                    return (url, "contact")
                }
                guard let url = await IconCache.shared.ensureAppIcon(
                    pkg: entry.pkg, hash: entry.appHash, label: entry.appLabel,
                    versionCode: appVersionCode, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher
                ) else { return nil }
                return (url, "appIcon")
            }
            let imageTask = Task<URL?, Never> {
                guard let imgKey = entry.imageKey else { return nil }
                return await IconCache.shared.ensureNotifImage(
                    key: imgKey, endpoint: endpoint, httpPort: httpPort, l2capFetcher: l2capFetcher
                )
            }

            func buildAttachments(
                primary: (url: URL, id: String)?, imageURL: URL?
            ) -> [UNNotificationAttachment] {
                var result: [UNNotificationAttachment] = []
                if let primary, let att = makeTempAttachment(from: primary.url, id: primary.id) {
                    result.append(att)
                }
                if let imageURL, let att = makeTempAttachment(from: imageURL, id: "notifImg") {
                    result.append(att)
                }
                return result
            }

            // Don't stall the banner on slow attachments: primary and
            // BigPicture share one 600ms grace window measured from post
            // start. Anything still pending posts without it, then updates
            // in place when it lands (same request identifier replaces the
            // delivered notification).
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            let remaining = Duration.milliseconds(max(0, 600 - elapsedMs))
            let primaryOutcome = await Self.valueWithin(primaryTask, deadline: remaining)
            let primary = primaryOutcome.value ?? nil
            let primaryPending = primaryOutcome.timedOut

            var firstImageURL: URL?
            var imagePending = false
            if let imgKey = entry.imageKey {
                if let cachedURL = IconCache.shared.cachedNotifImageURL(for: imgKey) {
                    firstImageURL = cachedURL
                } else {
                    // Primary may have won early, leaving grace for BigPicture.
                    let leftMs = max(0, 600 - Int(Date().timeIntervalSince(startedAt) * 1000))
                    if leftMs > 0 {
                        let imageOutcome = await Self.valueWithin(
                            imageTask, deadline: .milliseconds(leftMs)
                        )
                        firstImageURL = imageOutcome.value ?? nil
                        imagePending = imageOutcome.timedOut
                    } else {
                        imagePending = true
                    }
                }
            }

            let finalAttachments = buildAttachments(primary: primary, imageURL: firstImageURL)
            await MainActor.run {
                self.postBanner(entry: entry, sound: sound, attachments: finalAttachments)
            }

            // Rebuild attachments from source URLs: the OS may have consumed the
            // temp files backing the first post's attachments.
            if primaryPending || imagePending {
                let latePrimary = primaryPending ? await primaryTask.value : primary
                let lateImageURL = imagePending ? await imageTask.value : firstImageURL
                let updated = buildAttachments(primary: latePrimary, imageURL: lateImageURL)
                await MainActor.run {
                    self.postBanner(entry: entry, sound: .none, attachments: updated)
                }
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

    /// Races `task` against a deadline. A task group can't do this — leaving
    /// its scope awaits every child, and the child awaiting the unstructured
    /// `task.value` ignores cancellation, so the deadline never bounded
    /// anything. Here the loser is simply abandoned (still running, still
    /// awaitable by the caller afterwards); a once-resume box guarantees the
    /// continuation fires exactly once.
    static func valueWithin<T: Sendable>(
        _ task: Task<T, Never>, deadline: Duration
    ) async -> (value: T?, timedOut: Bool) {
        let box = OnceResumeBox<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<(value: T?, timedOut: Bool), Never>) in
                box.set(cont)
                Task {
                    box.resume((await task.value, false))
                }
                Task {
                    try? await Task.sleep(for: deadline)
                    box.resume((nil, true))
                }
            }
        } onCancel: {
            box.resume((nil, true))
        }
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
