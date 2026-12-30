import AppKit
import Foundation

extension LinkStore {
    func setLinkNotify(_ enabled: Bool) {
        guard enabled != isLinkNotifyEnabled else { return }
        isLinkNotifyEnabled = enabled
        if enabled {
            MacNotificationHub.shared.requestAuthorization()
        }
        applySmartSyncState()
        appendLog("link notifications: \(enabled ? "on" : "off")")
    }

    func setLinkPreviews(_ enabled: Bool) {
        guard enabled != isLinkPreviewsEnabled else { return }
        isLinkPreviewsEnabled = enabled
        if enabled {
            for case .link(let text, _) in clipboard.clipFeed {
                prefetchLinkPreviewIfNeeded(for: text)
            }
        }
        appendLog("link previews: \(enabled ? "on" : "off")")
    }

    /// On wake/reconnect with Smart Auto Sync, pull phone's latest clipboard.
    /// Only copies to Mac pasteboard if it is a genuinely new clip from the phone.

    func linkPreview(for url: URL) -> LinkPreview? {
        _ = clipboard.linkPreviewEpoch
        guard isLinkPreviewsEnabled else { return nil }
        return LinkPreviewCache.shared.memoryCachedPreview(for: url)
    }

    func ensureLinkPreview(for url: URL, onUpdate: (() -> Void)? = nil) {
        guard isLinkPreviewsEnabled else { return }
        LinkPreviewCache.shared.ensurePreview(for: url) { [weak self] in
            guard let self, self.isLinkPreviewsEnabled else { return }
            self.clipboard.linkPreviewEpoch &+= 1
            onUpdate?()
        }
    }

    func prefetchLinkPreviewIfNeeded(for text: String) {
        guard isLinkPreviewsEnabled, let url = text.singleLinkURL else { return }
        ensureLinkPreview(for: url)
    }

    /// “Sync Clipboard Images” — automatically syncs images copied to clipboard between
    /// Mac and Android. Defaults to ON.
    /// Newest Mac clip waiting for the Android screen to wake. One slot only.
}
