import AppKit
import Foundation
import UniformTypeIdentifiers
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

    private static let imageCategoryId = "ADBBLE_IMAGE_CATEGORY"
    public static let saveImageActionId = "ADBBLE_SAVE_IMAGE_ACTION"
    private static let imageNotificationId = "adbble-image"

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

        let saveImageAction = UNNotificationAction(
            identifier: Self.saveImageActionId,
            title: "Save to Downloads",
            options: [.foreground]
        )
        let imageCategory = UNNotificationCategory(
            identifier: Self.imageCategoryId,
            actions: [saveImageAction],
            intentIdentifiers: [],
            options: []
        )

        var categories: Set<UNNotificationCategory> = [linkCategory, imageCategory]
        categories.formUnion(NotificationForwarder.notificationCategories())
        center.setNotificationCategories(categories)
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
        DispatchQueue.main.async {
            if NotificationForwarder.shared.handleNotificationResponse(response) {
                completionHandler()
                return
            }
            let userInfo = response.notification.request.content.userInfo
            if let urlStr = userInfo["url"] as? String, let url = URL(string: urlStr) {
                NSWorkspace.shared.open(url)
            } else if let path = userInfo["imagePath"] as? String {
                if response.actionIdentifier == Self.saveImageActionId {
                    let source = URL(fileURLWithPath: path)
                    if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
                        let dest = downloads.appendingPathComponent(source.lastPathComponent)
                        try? FileManager.default.copyItem(at: source, to: dest)
                        NSSound(named: "Glass")?.play()
                    }
                } else if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                }
            }
            completionHandler()
        }
    }

    /// Displays an image received notification with preview attachment and "Save to Downloads" action.
    func notifyImage(tempFileURL: URL, source: String, sizeBytes: Int) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = "Image from \(source)"
        content.subtitle = "\(sizeBytes / 1024) KB • Copied to clipboard"
        content.body = "Tap to open or click Save to Downloads"
        content.categoryIdentifier = Self.imageCategoryId
        content.userInfo = ["imagePath": tempFileURL.path]

        if let ext = tempFileURL.pathExtension.isEmpty ? "png" : tempFileURL.pathExtension as String? {
            let scratchURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("adbble_notif_\(UUID().uuidString).\(ext)")
            // Copy because UNNotificationAttachment moves the provided URL out of place.
            if (try? FileManager.default.copyItem(at: tempFileURL, to: scratchURL)) != nil,
               let attachment = try? UNNotificationAttachment(identifier: "preview", url: scratchURL, options: nil) {
                content.attachments = [attachment]
            }
        }

        let request = UNNotificationRequest(
            identifier: "\(Self.imageNotificationId)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        center.add(request, withCompletionHandler: nil)
    }

    /// Displays a rich link notification using the shared clipboard link preview cache.
    /// Replaces any previous link notification.
    func notifyLink(url: URL, preview: LinkPreview? = nil) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        let host = (url.host ?? "Link").replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        let pageTitle = preview?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let siteName = preview?.siteName?.trimmingCharacters(in: .whitespacesAndNewlines)
        content.title = Self.notificationText(pageTitle, limit: 88)
            ?? Self.notificationText(siteName, limit: 88)
            ?? host
        let siteLabel = siteName.flatMap { $0.isEmpty ? nil : $0 }
        content.subtitle = pageTitle?.isEmpty == false ? (siteLabel ?? host) : host
        let description = preview?.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        content.body = Self.notificationText(description, limit: 120) ?? ""
        content.categoryIdentifier = Self.linkCategoryId
        content.userInfo = ["url": url.absoluteString]

        if let image = preview?.image ?? preview?.thumbnail,
           let tiff = image.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiff),
           let png = bitmap.representation(using: .png, properties: [:]) {
            let attachmentURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("adbble_link_preview_\(UUID().uuidString).png")
            if (try? png.write(to: attachmentURL, options: .atomic)) != nil,
               let attachment = try? UNNotificationAttachment(
                    identifier: "link-preview",
                    url: attachmentURL,
                    options: [UNNotificationAttachmentOptionsTypeHintKey: UTType.png.identifier]
               ) {
                content.attachments = [attachment]
            }
        }

        let request = UNNotificationRequest(
            identifier: Self.linkNotificationId,
            content: content,
            trigger: nil
        )
        center.add(request, withCompletionHandler: nil)
    }

    private static func notificationText(_ value: String?, limit: Int) -> String? {
        guard let value, !value.isEmpty else { return nil }
        guard value.count > limit else { return value }
        return String(value.prefix(limit - 1)) + "…"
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
