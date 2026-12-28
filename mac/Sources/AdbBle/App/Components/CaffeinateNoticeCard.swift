import AppKit
import Observation
import SwiftUI

struct CaffeinateNoticeCard: View {
    let expiresAt: Date
    let onStop: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let remaining = max(1, Int(ceil(expiresAt.timeIntervalSince(context.date) / 60)))
            NoticeCard(
                title: "Display Awake",
                detail: "Screen stays on",
                detailAccent: "\(remaining)m left",
                symbol: "cup.and.saucer.fill",
                tint: .orange,
                action: ("Stop", onStop)
            )
        }
    }
}
