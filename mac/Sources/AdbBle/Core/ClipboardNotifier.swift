import AppKit
import Foundation
import UserNotifications

/// Delivers Mac-side clipboard and link notifications.
/// Uses constant notification identifiers so new notifications replace
/// previous ones instead of stacking.
final class ClipboardNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ClipboardNotifier()

    private static let linkCategoryId = "ADBBLE_LINK_CATEGORY"
    private static let openLinkActionId = "ADBBLE_OPEN_LINK_ACTION"
    private static let linkNotificationId = "adbble-link"
    private static let textNotificationId = "adbble-text"

    private var hasRequestedAuthorization = false

    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        return UNUserNotificationCenter.current()
    }

    override init() {
        super.init()
        center?.delegate = self
        setupCategories()
    }

    private func setupCategories() {
        guard let center else { return }
        let openAction = UNNotificationAction(
            identifier: Self.openLinkActionId,
            title: "Open Link",
            options: [.foreground]
        )
        let linkCategory = UNNotificationCategory(
            identifier: Self.linkCategoryId,
            actions: [openAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([linkCategory])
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

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let urlStr = userInfo["url"] as? String, let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
        }
        completionHandler()
    }

    /// Displays a rich link notification with domain title, URL subtitle, and "Open Link" action.
    /// Replaces any previous link notification.
    func notifyLink(url: URL, source: String) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        let domain = url.host ?? "Link"
        content.title = "\(domain) · \(source)"
        content.subtitle = url.absoluteString
        content.body = "Tap or click Open Link to open in browser"
        content.categoryIdentifier = Self.linkCategoryId
        content.userInfo = ["url": url.absoluteString]

        let request = UNNotificationRequest(
            identifier: Self.linkNotificationId,
            content: content,
            trigger: nil
        )
        center.add(request, withCompletionHandler: nil)
    }

    /// Displays a plain text clipboard notification. Replaces any previous text notification.
    func notifyText(title: String, body: String) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body.count > 240 ? String(body.prefix(240)) + "…" : body

        let request = UNNotificationRequest(
            identifier: Self.textNotificationId,
            content: content,
            trigger: nil
        )
        center.add(request, withCompletionHandler: nil)
    }

    func notify(title: String, body: String) {
        notifyText(title: title, body: body)
    }
}
