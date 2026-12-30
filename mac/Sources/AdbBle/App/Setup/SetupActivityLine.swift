import SwiftUI

struct SetupActivityLine: View {
    let activity: SetupCoordinator.Activity

    var body: some View {
        if let message = activity.message {
            HStack(alignment: .top, spacing: 6) {
                icon
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.opacity)
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    var icon: some View {
        switch activity {
        case .working:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 12, height: 12)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
                .symbolReplaceTransition()
        case .failure:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
                .symbolReplaceTransition()
        case .idle:
            EmptyView()
        }
    }

    var color: Color {
        switch activity {
        case .failure: return .orange
        case .success, .working, .idle: return .secondary
        }
    }
}
