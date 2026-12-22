import Observation
import SwiftUI

/// In-app notices pinned below the tab content, visible on every tab:
/// the global error (`model.errorText`, presented) plus the phone-app
/// update task. Dismissal is the SF Symbol button (or Done on updated);
/// the in-flight update cannot be dismissed.
struct AppNoticeBanner: View {
    @Bindable var model: AppModel

    static func hasContent(for model: AppModel) -> Bool {
        if model.errorPresentation != nil { return true }
        if case .idle = model.phoneUpdateState { return false }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let presentation = model.errorPresentation {
                NoticeCard(
                    title: presentation.title,
                    detail: presentation.detail,
                    symbol: "exclamationmark.triangle.fill",
                    tint: .orange,
                    onDismiss: {
                        model.errorText = nil
                    }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            phoneNotice
        }
    }

    @ViewBuilder
    private var phoneNotice: some View {
        switch model.phoneUpdateState {
        case .idle:
            EmptyView()
        case .updating(let phase):
            NoticeCard(
                title: "Updating Android app",
                detail: phase,
                symbol: nil,
                tint: .accentColor,
                showsSpinner: true
            )
            .transition(.move(edge: .bottom).combined(with: .opacity))
        case .updated:
            NoticeCard(
                title: "Android app updated to \(SetupConfig.bundledAppVersionName)",
                detail: nil,
                symbol: "checkmark.circle.fill",
                tint: .green,
                action: ("Done", {
                    model.phoneUpdateState = .idle
                })
            )
            .transition(.move(edge: .bottom).combined(with: .opacity))
        case .failed(let message):
            NoticeCard(
                title: "Couldn’t update Android app",
                detail: message,
                symbol: "exclamationmark.circle.fill",
                tint: .orange,
                action: ("Retry", {
                    Task { await model.updatePhoneApp() }
                }),
                onDismiss: {
                    model.phoneUpdateState = .idle
                }
            )
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// One notice card for every notice kind: continuous rounded card, material,
/// neutral stroke, status symbol (or spinner), clamped title/detail with full
/// text on hover, optional glass action, optional SF Symbol dismiss.
private struct NoticeCard: View {
    let title: String
    let detail: String?
    let symbol: String?
    let tint: Color
    var showsSpinner = false
    var action: (title: String, handler: () -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            // Fixed box: every glyph (circle, triangle, spinner) centers in
            // the same 20pt slot instead of riding its own font metrics.
            ZStack {
                if showsSpinner {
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
            }
            .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let detail {
                    Text(detail)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(detail)
                }
            }

            Spacer(minLength: 4)

            if let action {
                GlassCapsuleButton(title: action.title, tint: tint, action: action.handler)
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
                .help("Dismiss")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.8))
        .shadow(color: .black.opacity(0.10), radius: 5, y: 2)
        .accessibilityElement(children: .contain)
    }
}

/// One glass capsule for the notice actions (Done / Retry).
private struct GlassCapsuleButton: View {
    let title: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(tint)
                .padding(.horizontal, 13)
                .padding(.vertical, 5)
                .frame(minWidth: 54)
                .contentShape(Capsule())
                .liquidGlass(
                    tint: tint,
                    tintOpacity: 0.36,
                    interactive: true,
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }
}
