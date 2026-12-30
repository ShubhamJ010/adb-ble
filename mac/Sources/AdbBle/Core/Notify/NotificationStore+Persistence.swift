import Foundation
import SwiftUI

extension NotificationStore {
    func persistNotifHistory() {
        // Encoding 100 entries on the main actor stalls the UI during notif bursts;
        // coalesce rapid updates and encode off the main thread.
        persistNotifWork?.cancel()
        let snapshot = notifHistory
        let defaults = self.defaults
        let work = DispatchWorkItem {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            defaults.set(data, forKey: Keys.notifHistory)
        }
        persistNotifWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.75, execute: work)
    }

    /// Toggles link-specific notifications with rich domain and "Open Link" button.
}
