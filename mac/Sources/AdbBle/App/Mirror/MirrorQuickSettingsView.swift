import Observation
import SwiftUI

/// Lightweight observable UI state shared between `MirrorPanelController` and
/// `MirrorWindowView` so toggling Quick Settings or updating the snapped side
/// animates in place without replacing `NSHostingView.rootView`.
@Observable
final class MirrorPanelState {
    var isQuickSettingsOpen = false
    var snapSide: MirrorPanelController.SnapSide = .right
    /// Pocket edge Apps tab revealed state (drives the Liquid Glass morph).
    var isPocketTabRevealed = false
}

/// Bundled callbacks for `MirrorQuickSettingsSheet` so `MirrorWindowView`
/// doesn't carry six separate forwarding closure properties.
struct MirrorQuickSettingsActions {
    var onSetSnapSide: (MirrorPanelController.SnapSide) -> Void = { _ in }
    var onClose: () -> Void = {}
    var onPocket: () -> Void = {}
    var onRotate: () -> Void = {}
    var onScreenshot: () -> Void = {}
    var onOpenAllSettings: () -> Void = {}
}

/// Minimalist Apple Liquid Glass quick settings sheet anchored to the bottom
/// ~60% of the mirror screen. Opened/closed with `⌘,`, `Esc`, or clicking above it.
struct MirrorQuickSettingsSheet: View {
    @Bindable var model: AppModel
    @Bindable var state: MirrorPanelState
    var accentTint: Color = .teal
    let isSingleAppMode: Bool
    var isLandscape: Bool = false
    let actions: MirrorQuickSettingsActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var sheetShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: isLandscape ? 16 : 18, style: .continuous)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.14)

            if isLandscape {
                landscapeBody
            } else {
                portraitBody
            }

            Divider().opacity(0.14)
            actionBar
        }
        .background(sheetShape.fill(Color.black.opacity(0.42)))
        .liquidGlass(tint: accentTint, tintOpacity: 0.16, clear: false, in: sheetShape, fallbackMaterial: .ultraThinMaterial)
        .overlay(
            sheetShape.strokeBorder(accentTint.opacity(0.38), lineWidth: 0.85)
        )
        .clipShape(sheetShape)
        .shadow(color: .black.opacity(0.32), radius: 20, y: -2)
        .tint(accentTint)
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: state.snapSide)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quick mirror settings")
    }

    private var header: some View {
        VStack(spacing: isLandscape ? 3 : 6) {
            Capsule()
                .fill(Color.white.opacity(0.28))
                .frame(width: 28, height: 3)
                .padding(.top, isLandscape ? 5 : 8)

            HStack(spacing: 6) {
                Text("Quick Settings")
                    .font(.system(size: isLandscape ? 11.5 : 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.96))
                Spacer(minLength: 0)
                Text("⌘,")
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.68))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .liquidGlass(tint: accentTint, tintOpacity: 0.12, clear: true, in: Capsule())
                Button(action: actions.onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.84))
                        .frame(width: isLandscape ? 18 : 20, height: isLandscape ? 18 : 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .liquidGlass(tint: accentTint, tintOpacity: 0.14, interactive: true, clear: true, in: Circle())
                .accessibilityLabel("Close quick settings")
                .help("Close (⌘, or Esc)")
            }
            .padding(.horizontal, 12)
        }
        .padding(.bottom, isLandscape ? 5 : 8)
    }

    private var portraitBody: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 14) {
                segmentedControls(spacing: 10)

                Divider()
                    .opacity(0.14)
                    .padding(.horizontal, 2)

                toggleControls(rowHeight: 28)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
    }

    private var landscapeBody: some View {
        HStack(alignment: .center, spacing: 18) {
            segmentedControls(spacing: 7)
                .frame(maxWidth: .infinity)

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(width: 1)
                .padding(.vertical, 6)

            toggleControls(rowHeight: 22)
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxHeight: .infinity)
    }

    private func segmentedControls(spacing: CGFloat) -> some View {
        VStack(spacing: spacing) {
            QuickSegmentRow(label: "Size") {
                Picker("Size", selection: Binding(get: { model.settings.mirrorSizeRaw }, set: { model.settings.mirrorSizeRaw = $0 })) {
                    Text("S").tag("s")
                    Text("M").tag("m")
                    Text("L").tag("l")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
            }

            QuickSegmentRow(label: "Side") {
                Picker(
                    "Side",
                    selection: Binding(
                        get: { state.snapSide },
                        set: { actions.onSetSnapSide($0) }
                    )
                ) {
                    Label("Left", systemImage: "rectangle.lefthalf.filled")
                        .tag(MirrorPanelController.SnapSide.left)
                    Label("Right", systemImage: "rectangle.righthalf.filled")
                        .tag(MirrorPanelController.SnapSide.right)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
            }

            QuickSegmentRow(label: "Quality") {
                Picker("Quality", selection: Binding(get: { model.settings.mirrorQualityRaw }, set: { model.settings.mirrorQualityRaw = $0 })) {
                    Text("Auto").tag("auto")
                    Text("60 fps").tag("high")
                    Text("Saver").tag("saver")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
            }
        }
    }

    private func toggleControls(rowHeight: CGFloat) -> some View {
        VStack(spacing: isLandscape ? 1 : 2) {
            QuickToggleRow(
                icon: "cursorarrow.motionlines",
                title: "Focus on hover",
                rowHeight: rowHeight,
                isOn: Binding(get: { model.settings.isMirrorHoverFocusEnabled }, set: { model.settings.isMirrorHoverFocusEnabled = $0 })
            )
            QuickToggleRow(
                icon: "pin",
                title: "Always on top",
                rowHeight: rowHeight,
                isOn: Binding(get: { model.settings.isMirrorAlwaysOnTop }, set: { model.settings.isMirrorAlwaysOnTop = $0 })
            )
            QuickToggleRow(
                icon: "moon",
                title: "Keep screen off",
                rowHeight: rowHeight,
                isOn: Binding(get: { model.settings.isMirrorScreenOffEnabled }, set: { model.settings.isMirrorScreenOffEnabled = $0 })
            )
            QuickToggleRow(
                icon: "iphone.and.arrow.right.inward",
                title: "Auto pocket",
                rowHeight: rowHeight,
                isOn: Binding(get: { model.settings.isMirrorAutoPocketEnabled }, set: { model.settings.isMirrorAutoPocketEnabled = $0 })
            )
        }
    }

    private var actionBar: some View {
        GlassGroup(spacing: 6) {
            HStack(spacing: isLandscape ? 6 : 5) {
                QuickActionPill(
                    icon: "iphone.and.arrow.right.inward",
                    title: "Pocket",
                    accentTint: accentTint,
                    compactHorizontal: isLandscape,
                    action: actions.onPocket
                )
                if !isSingleAppMode {
                    QuickActionPill(
                        icon: "rotate.right",
                        title: "Rotate",
                        accentTint: accentTint,
                        compactHorizontal: isLandscape,
                        action: actions.onRotate
                    )
                }
                QuickActionPill(
                    icon: "camera",
                    title: "Shot",
                    accentTint: accentTint,
                    compactHorizontal: isLandscape,
                    action: actions.onScreenshot
                )
                QuickActionPill(
                    icon: "slider.horizontal.3",
                    title: "All…",
                    accentTint: accentTint,
                    compactHorizontal: isLandscape,
                    action: actions.onOpenAllSettings
                )
            }
            .padding(.horizontal, isLandscape ? 14 : 12)
            .padding(.vertical, isLandscape ? 7 : 10)
        }
    }
}

private struct QuickSegmentRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.76))
                .frame(width: 48, alignment: .leading)
            Spacer(minLength: 4)
            content
        }
    }
}

private struct QuickToggleRow: View {
    let icon: String
    let title: String
    var rowHeight: CGFloat = 24
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.65))
                .frame(width: 14, alignment: .center)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.90))
                .lineLimit(1)
            Spacer(minLength: 4)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel(title)
        }
        .frame(height: rowHeight)
    }
}

private struct QuickActionPill: View {
    let icon: String
    let title: String
    let accentTint: Color
    var compactHorizontal: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    private var pillShape: Capsule {
        Capsule()
    }

    var body: some View {
        Button(action: action) {
            Group {
                if compactHorizontal {
                    HStack(spacing: 5) {
                        Image(systemName: icon)
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(title)
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .frame(height: 27)
                } else {
                    VStack(spacing: 3) {
                        Image(systemName: icon)
                            .font(.system(size: 11, weight: .semibold))
                        Text(title)
                            .font(.system(size: 9.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .frame(height: 36)
                }
            }
            .foregroundStyle(isHovered ? accentTint : .white.opacity(0.90))
            .frame(maxWidth: .infinity)
            .contentShape(pillShape)
        }
        .buttonStyle(.plain)
        .liquidGlass(
            tint: accentTint,
            tintOpacity: isHovered ? 0.26 : 0.08,
            interactive: true,
            clear: true,
            in: pillShape
        )
        .overlay(
            pillShape.strokeBorder(
                (isHovered ? accentTint : Color.white).opacity(isHovered ? 0.40 : 0.12),
                lineWidth: 0.6
            )
        )
        .onHover { isHovered = $0 }
        .accessibilityLabel(title)
    }
}
