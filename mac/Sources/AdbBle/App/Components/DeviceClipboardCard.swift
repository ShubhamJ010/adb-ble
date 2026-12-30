import SwiftUI

/// Clipboard section on the Device tab between telemetry and the storage mount.
/// Renders the newest clip as a tactile folio sheet with an overlapping
/// Liquid Glass Twin Notch (icon-only sync bridge or Pull/Push capsule plus
/// a dedicated circular History button for the Spotlight panel `⌃⌘V`).
struct DeviceClipboardCard: View {
    let model: AppModel
    let onShowHistory: (() -> Void)?

    static let notchHeight: CGFloat = 32
    static let notchOverlap: CGFloat = 15

    @Namespace private var notchGlass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            latestClip
            twinNotch
                .padding(.top, -Self.notchOverlap)
                .zIndex(2)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var twinNotch: some View {
        GlassGroup(spacing: 7) {
            HStack(alignment: .center, spacing: 7) {
                ClipStatusCard(model: model, glassNamespace: notchGlass)
                historyButton
            }
        }
    }

    private var latestClip: some View {
        ZStack {
            if let item = model.clipboard.clipFeed.first {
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
            value: model.clipboard.clipFeed.first?.id
        )
    }

    private var emptyState: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return HStack(spacing: 7) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.tertiary)
            Text("Nothing copied yet — copy on your phone")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.88)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        .frame(height: DeviceLatestClipCard.height)
        .background(
            Color.primary.opacity(0.03),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                Color.primary.opacity(0.08),
                style: StrokeStyle(lineWidth: 0.8, dash: [4, 4])
            )
        )
    }

    private var historyButton: some View {
        Button {
            onShowHistory?()
        } label: {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.88))
                .frame(width: Self.notchHeight, height: Self.notchHeight)
                .contentShape(Circle())
        }
        .buttonStyle(NotchPressButtonStyle())
        .liquidGlass(interactive: true, in: Circle())
        .liquidGlassID("clipHistory", in: notchGlass)
        .help("Clipboard history (⌃⌘V)")
        .accessibilityLabel("Open clipboard history")
    }
}

/// Tactile press scale for Liquid Glass notch controls (Emil-style 140ms feedback).
struct NotchPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .animation(
                reduceMotion ? nil : .easeOut(duration: 0.14),
                value: configuration.isPressed
            )
    }
}
