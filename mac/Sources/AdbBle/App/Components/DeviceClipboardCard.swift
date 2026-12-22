import SwiftUI

/// Clipboard section on the Device tab between telemetry and the storage mount.
/// Shows only the newest clip in a compact fixed-height card so replacing clips
/// never resizes the tab; the clipboard footer keeps sync status, manual
/// Pull/Push controls, and the history button for the Spotlight panel (`⌃⌘V`).
struct DeviceClipboardCard: View {
    let model: AppModel
    let onShowHistory: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            latestClip
            HStack(alignment: .center, spacing: 8) {
                ClipStatusCard(model: model)
                    .frame(maxWidth: .infinity)
                historyButton
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var latestClip: some View {
        ZStack {
            if let item = model.clipFeed.first {
                DeviceLatestClipCard(item: item, model: model)
                    .id(item.id)
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .top)
                                .combined(with: .opacity)
                                .combined(with: .scale(scale: 0.96, anchor: .top)),
                            removal: .opacity
                                .combined(with: .scale(scale: 0.97, anchor: .top))
                        )
                    )
            } else {
                emptyState
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        .frame(height: DeviceLatestClipCard.height)
        .frame(maxWidth: .infinity)
        .clipped()
        .animation(
            reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
            value: model.clipFeed.first?.id
        )
    }

    private var emptyState: some View {
        VStack(spacing: 4) {
            Image(systemName: "rectangle.stack.badge.plus")
                .font(.system(size: 18, weight: .light))
                .foregroundStyle(.tertiary)
            Text("Nothing copied yet")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("Copy text, a link, or an image on your phone.")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity)
        .frame(height: DeviceLatestClipCard.height)
        .background(
            Color.primary.opacity(0.03),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    Color.primary.opacity(0.06),
                    style: StrokeStyle(lineWidth: 0.8, dash: [4, 4])
                )
        )
    }

    private var historyButton: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            onShowHistory?()
        } label: {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.82))
                .frame(width: 44, height: model.isSmartAutoSync ? 44 : 52)
                .contentShape(shape)
                .liquidGlass(interactive: true, in: shape)
        }
        .buttonStyle(.plain)
        .help("Clipboard history (⌃⌘V)")
        .accessibilityLabel("Open clipboard history")
    }
}
