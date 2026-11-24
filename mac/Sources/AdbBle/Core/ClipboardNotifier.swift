import Foundation
import UserNotifications

/// Delivers Mac-side clipboard notifications: handover (the phone's latest copy
/// on wake) and the optional "Notify Clipboard Changes" alerts. Silent by
/// design — the body is the payload.
final class ClipboardNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ClipboardNotifier()

    private var hasRequestedAuthorization = false

    /// `nil` when running the bare `swift build` binary (no bundle id), where
    /// asking `UNUserNotificationCenter` for its center would trap.
    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        return UNUserNotificationCenter.current()
    }

    override init() {
        super.init()
        center?.delegate = self
    }

    func requestAuthorization() {
        guard let center, !hasRequestedAuthorization else { return }
        hasRequestedAuthorization = true
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func notify(title: String, body: String) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body.count > 240 ? String(body.prefix(240)) + "…" : body

        let request = UNNotificationRequest(
            identifier: "handover-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        center.add(request, withCompletionHandler: nil)
    }
}
