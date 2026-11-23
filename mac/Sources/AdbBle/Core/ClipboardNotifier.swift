import Foundation
import UserNotifications

/// Delivers Mac-side clipboard notifications: handover (the phone's latest copy
/// on wake) and the optional "Notify Clipboard Changes" alerts. Silent by
/// design — the body is the payload.
final class ClipboardNotifier {
    static let shared = ClipboardNotifier()

    private var hasRequestedAuthorization = false

    /// `nil` when running the bare `swift build` binary (no bundle id), where
    /// asking `UNUserNotificationCenter` for its center would trap.
    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        return UNUserNotificationCenter.current()
    }

    func requestAuthorization() {
        guard let center, !hasRequestedAuthorization else { return }
        hasRequestedAuthorization = true
        center.requestAuthorization(options: [.alert]) { _, _ in }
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
