import Observation
import SwiftUI

/// Compact in-app task feedback for the temporary ADB Android app update.
struct PhoneUpdateTaskBanner: View {
    @Bindable var model: AppModel

    @ViewBuilder
    var body: some View {
        switch model.phoneUpdateState {
        case .idle:
            EmptyView()
        case .updating(let phase):
            banner(
                title: "Updating Android app",
                detail: phase,
                symbol: nil,
                tint: .accentColor
            )
        case .updated:
            banner(
                title: "Android app updated to \(SetupConfig.bundledAppVersionName)",
                detail: nil,
                symbol: "checkmark.circle.fill",
                tint: .green
            ) {
                Button {
                    model.phoneUpdateState = .idle
                } label: {
                    Text("Done")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 5)
                        .frame(minWidth: 54)
                        .contentShape(Capsule())
                        .liquidGlass(
                            tint: .green,
                            tintOpacity: 0.36,
                            interactive: true,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
            }
        case .failed(let message):
            banner(
                title: "Couldn’t update Android app",
                detail: message,
                symbol: "exclamationmark.circle.fill",
                tint: .orange
            ) {
                Button("Retry") {
                    Task { await model.updatePhoneApp() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }

    private func banner<Action: View>(
        title: String,
        detail: String?,
        symbol: String?,
        tint: Color,
        @ViewBuilder action: () -> Action = { EmptyView() }
    ) -> some View {
        HStack(spacing: 9) {
            if symbol == nil {
                ProgressView()
                    .controlSize(.small)
                    .tint(tint)
                    .accessibilityLabel("Updating")
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 4)
            action()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.8))
        .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
        .accessibilityElement(children: .contain)
    }
}
