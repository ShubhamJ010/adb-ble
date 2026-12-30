import AppKit
import Foundation

extension NotificationStore {
    /// Single point of dispatch for clipboard and rich link notifications.
    /// Replaces previous notification rather than stacking.
    func notifyClipNotification(_ text: String, source: String) {
        if let url = text.singleLinkURL, isLinkNotifyEnabled {
            let preview = isLinkPreviewsEnabled
                ? LinkPreviewCache.shared.cachedPreview(for: url)
                : nil
            MacNotificationHub.shared.notifyLink(url: url, preview: preview)
            if isLinkPreviewsEnabled, case nil = preview {
                link.ensureLinkPreview(for: url) { [weak self] in
                    guard let self,
                          self.isLinkNotifyEnabled,
                          self.isLinkPreviewsEnabled,
                          let preview = LinkPreviewCache.shared.cachedPreview(for: url) else { return }
                    MacNotificationHub.shared.notifyLink(url: url, preview: preview)
                }
            }
        } else if isClipboardNotifyEnabled {
            MacNotificationHub.shared.notifyText(title: "From \(source)", body: text)
        }
    }
}
