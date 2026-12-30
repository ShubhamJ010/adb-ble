import AppKit
import SwiftUI

struct CallWidgetCard: View {
    let call: PhoneCallState
    @Bindable var model: AppModel
    @State var avatar: NSImage?

    var isRinging: Bool { call.state == "ringing" }
    var resolvedName: String? {
        let trimmed = call.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("Incoming Call") != .orderedSame else { return nil }
        return trimmed
    }
    var displayTitle: String {
        resolvedName ?? call.number ?? (isRinging ? "Incoming call" : "Active call")
    }
    var displaySubtitle: String {
        let phase = isRinging ? "Incoming call" : "Active call"
        if resolvedName != nil, let number = call.number, !number.isEmpty {
            return "\(phase) · \(number)"
        }
        return phase
    }

    var body: some View {
        HStack(spacing: 10) {
            callAvatar

            VStack(alignment: .leading, spacing: 2.5) {
                Text(displayTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(displaySubtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.green.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 6)

            HStack(spacing: 6) {
                if isRinging {
                    WidgetCircleButton(
                        systemImage: "phone.fill",
                        tint: .green,
                        label: "Answer call",
                        action: { model.notifications.respondToCall("accept") }
                    )
                }
                WidgetCircleButton(
                    systemImage: "phone.down.fill",
                    tint: .red,
                    label: isRinging ? "Decline call" : "End call",
                    action: { model.notifications.respondToCall("reject") }
                )
            }
        }
        .widgetCardRow(tint: .green)
        .task(id: call.contactHash) {
            guard let hash = call.contactHash, !hash.isEmpty else {
                avatar = nil
                return
            }
            avatar = await model.notifications.loadCallAvatar(hash: hash)
        }
    }

    @ViewBuilder
    var callAvatar: some View {
        // Cached contact PNGs already have circular alpha; clip to Circle so no squircle shows behind them.
        Group {
            if let avatar {
                Image(nsImage: avatar)
                    .resizable()
                    .scaledToFill()
                    .clipShape(Circle())
            } else {
                let initials = callInitials(from: resolvedName ?? "")
                ZStack {
                    Circle().fill(Color.primary.opacity(0.12))
                    if initials.isEmpty {
                        Image(systemName: "person.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                    } else {
                        Text(initials)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                    }
                }
            }
        }
        .frame(width: 42, height: 42)
        .shadow(color: .black.opacity(0.16), radius: 3, x: 0, y: 1.5)
        .accessibilityHidden(true)
    }
}
