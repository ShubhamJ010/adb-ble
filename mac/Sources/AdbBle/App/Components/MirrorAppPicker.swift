import SwiftUI

/// Shared MD3 tonal pairing for both Apps picker buttons.
private struct MirrorAppPickerPalette {
    let deepPrimary: Color
    let containerTint: Color
    let symbolFrame: Color
    let symbolDots: Color
    let rimColor: Color

    init(theme: PhoneTheme?, colorScheme: ColorScheme) {
        deepPrimary = theme?.primaryColor ?? .accentColor
        let brightPrimary = theme?.primaryDarkColor ?? theme?.primaryColor ?? .accentColor
        let lightContainer = theme?.primaryContainerColor ?? theme?.primaryColor ?? .accentColor
        let accentDots = theme?.tertiaryColor ?? theme?.secondaryColor ?? deepPrimary
        containerTint = colorScheme == .dark ? deepPrimary : lightContainer
        symbolFrame = colorScheme == .dark ? brightPrimary : deepPrimary
        symbolDots = colorScheme == .dark ? lightContainer : accentDots
        rimColor = colorScheme == .dark ? brightPrimary : deepPrimary
    }
}

/// Pill companion button to `ScrcpyLaunchTile`: opens a popup list with the
/// current/last app under Last opened and the phone's 10 most-used apps
/// (ranked by Android usage stats, not notification interactions) below it.
struct MirrorAppPickerButton: View {
    let pinnedPackage: String?
    let pinnedLabel: String?
    let mirroredApps: [AppListStore.MirroredAppEntry]
    var showTopApps: Bool = true
    let iconEpoch: Int
    let isEnabled: Bool
    var theme: PhoneTheme? = nil
    var onOpen: (() -> Void)? = nil
    let onPick: (String) -> Void
    var onTogglePin: ((String) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var isPresented = false
    @State private var isHovered = false

    var body: some View {
        let palette = MirrorAppPickerPalette(theme: theme, colorScheme: colorScheme)
        let deepPrimary = palette.deepPrimary
        let containerTint = palette.containerTint
        let symbolFrame = palette.symbolFrame
        let symbolDots = palette.symbolDots
        let rimColor = palette.rimColor

        Button {
            isPresented.toggle()
            if isPresented { onOpen?() }
        } label: {
            // Same 46pt circle + caption layout as ScrcpyLaunchTile so the
            // two circles (and captions) align side by side.
            VStack(spacing: 4) {
                Image(systemName: "apps.iphone")
                    .font(.system(size: 17, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(
                        isEnabled ? symbolFrame : Color.secondary,
                        isEnabled ? symbolDots : Color.secondary.opacity(0.7)
                    )
                    .frame(width: 46, height: 46)
                    .background {
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [
                                        containerTint.opacity(isHovered ? 0.50 : 0.36),
                                        containerTint.opacity(isHovered ? 0.28 : 0.18),
                                        containerTint.opacity(0.08),
                                    ],
                                    center: .center,
                                    startRadius: 1,
                                    endRadius: 24
                                )
                            )
                    }
                    .liquidGlass(
                        tint: containerTint,
                        tintOpacity: isHovered ? 0.62 : 0.50,
                        interactive: true,
                        clear: false,
                        in: Circle()
                    )
                    .overlay(
                        Circle().strokeBorder(
                            rimColor.opacity(isHovered ? 0.60 : 0.34),
                            lineWidth: isHovered ? 1.0 : 0.75)
                    )
                    .shadow(
                        color: deepPrimary.opacity(isHovered ? 0.38 : 0.16),
                        radius: isHovered ? 7 : 3, y: 1)
                Text("Apps")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help("Choose an app to mirror")
        .opacity(isEnabled ? 1 : 0.48)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Choose app to mirror")
        .accessibilityHint("Shows the last opened app and the phone's 10 most-used apps")
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            MirrorAppPickerList(
                pinnedPackage: pinnedPackage,
                pinnedLabel: pinnedLabel,
                mirroredApps: showTopApps ? mirroredApps : [],
                iconEpoch: iconEpoch,
                onPick: { package in
                    isPresented = false
                    onPick(package)
                },
                onTogglePin: onTogglePin
            )
        }
    }
}

/// Bundled callbacks for the edge-attached Apps tab so the mirror view does
/// not need to know how the pocket controller tracks hover and popovers.
struct MirrorPocketActions {
    var onTabHoverChanged: (Bool) -> Void = { _ in }
    var onPopoverChanged: (Bool) -> Void = { _ in }
    var onPick: (String) -> Void = { _ in }
}

/// Edge-attached Liquid Glass Apps tab for a pocketed mirror. Hidden at rest;
/// on hover it blooms out of the mirror seam into a round glass button. It
/// lives inside the mirror panel so the glass samples the mirror and shares
/// its edge instead of floating as a detached panel.
struct MirrorPocketEdgeTab: View {
    @Bindable var model: AppModel
    @Bindable var state: MirrorPanelState
    let side: MirrorPanelController.SnapSide
    /// Tab center on the mirror corner, in the panel's flipped view coordinates.
    let anchor: CGPoint
    let actions: MirrorPocketActions

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glassNamespace
    @State private var isPresented = false
    @State private var isHovered = false

    private var isRevealed: Bool { state.isPocketAppsRevealed }
    private var isEnabled: Bool { model.device.isAdbConnected }

    private var tabSize: CGSize {
        let side = MirrorPanelController.pocketEdgeTabSize
        return CGSize(width: side, height: side)
    }

    private var tabShape: Circle {
        Circle()
    }

    private var morphAnimation: Animation {
        isRevealed
            ? .timingCurve(0.32, 0.72, 0, 1, duration: 0.28)
            : .timingCurve(0.23, 1, 0.32, 1, duration: 0.18)
    }

    var body: some View {
        let palette = MirrorAppPickerPalette(theme: model.device.phoneTheme, colorScheme: colorScheme)
        let size = tabSize
        let hitPadding = MirrorPanelController.pocketEdgeTabHitPadding

        GlassGroup(spacing: 18) {
            Button {
                isPresented.toggle()
            } label: {
                Image(systemName: "apps.iphone")
                    .font(.system(size: 17, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(
                        isEnabled ? palette.symbolFrame : Color.secondary,
                        isEnabled ? palette.symbolDots : Color.secondary.opacity(0.7)
                    )
                    .frame(width: size.width, height: size.height)
                    .liquidGlass(
                        tint: palette.containerTint,
                        tintOpacity: isHovered ? 0.32 : 0.20,
                        interactive: true,
                        clear: true,
                        in: tabShape
                    )
                    .liquidGlassID("pocket-edge-apps", in: glassNamespace)
                    .overlay(
                        tabShape.strokeBorder(
                            palette.rimColor.opacity(isHovered ? 0.46 : 0.24),
                            lineWidth: isHovered ? 0.9 : 0.7
                        )
                    )
                    .padding(hitPadding)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PocketEdgeTabButtonStyle())
            .onHover { hovering in
                isHovered = hovering
                actions.onTabHoverChanged(hovering)
            }
            .onChange(of: isPresented) { _, presented in
                if presented { model.appList.refreshTopApps() }
                actions.onPopoverChanged(presented)
            }
            .help("Choose an app to open from pocket")
            .opacity(isEnabled ? 1 : 0.48)
            .accessibilityLabel("Choose app to mirror")
            .popover(
                isPresented: $isPresented,
                arrowEdge: side == .right ? .trailing : .leading
            ) {
                MirrorAppPickerList(
                    pinnedPackage: model.appList.mirrorTargetPackage,
                    pinnedLabel: model.appList.mirrorTargetLabel,
                    mirroredApps: model.settings.isMirrorTopAppsEnabled
                        ? model.appList.topMirroredApps() : [],
                    iconEpoch: model.appList.iconCacheEpoch,
                    onPick: { package in
                        isPresented = false
                        actions.onPick(package)
                    },
                    onTogglePin: { pkg in
                        model.appList.togglePinMirrorApp(pkg)
                    }
                )
            }
        }
        .scaleEffect(
            isRevealed ? 1 : 0.08,
            anchor: UnitPoint(x: side == .right ? 0.84 : 0.16, y: 0.70)
        )
        .opacity(isRevealed ? 1 : 0)
        .allowsHitTesting(isRevealed)
        .position(x: anchor.x, y: anchor.y)
        .animation(reduceMotion ? nil : morphAnimation, value: isRevealed)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isHovered)
    }
}

private struct PocketEdgeTabButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(
                .timingCurve(0.23, 1, 0.32, 1, duration: 0.12),
                value: configuration.isPressed
            )
    }
}

struct MirrorAppPickerList: View {
    let pinnedPackage: String?
    let pinnedLabel: String?
    let mirroredApps: [AppListStore.MirroredAppEntry]
    let iconEpoch: Int
    let onPick: (String) -> Void
    var onTogglePin: ((String) -> Void)? = nil

    private var topMirroredRows: [AppListStore.MirroredAppEntry] {
        mirroredApps.filter { $0.package != pinnedPackage }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let pinnedPackage {
                let isPinned = mirroredApps.first(where: { $0.package == pinnedPackage })?.isPinned ?? false
                sectionHeader("Last opened", systemImage: "app.fill")
                appRow(
                    package: pinnedPackage,
                    label: pinnedLabel ?? BatteryStatusText.shortAppName(forPackage: pinnedPackage),
                    subtitle: nil,
                    isPinned: isPinned
                )
                if !topMirroredRows.isEmpty {
                    Divider().padding(.vertical, 4)
                }
            }

            sectionHeader("Top mirrored", systemImage: "chart.bar.fill")
            if topMirroredRows.isEmpty {
                Text("Apps you open in Mirror will appear here, sorted by opens.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 4)
            } else {
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(topMirroredRows) { app in
                            appRow(
                                package: app.package,
                                label: app.label,
                                subtitle: formattedCount(app.count, isPinned: app.isPinned),
                                isPinned: app.isPinned
                            )
                        }
                    }
                }
                .frame(height: min(CGFloat(topMirroredRows.count) * 32, 286))
            }
        }
        .padding(10)
        .frame(width: 244)
    }

    private func sectionHeader(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 8.5, weight: .semibold))
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .textCase(.uppercase)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.bottom, 3)
    }

    private func appRow(package: String, label: String, subtitle: String?, isPinned: Bool) -> some View {
        HStack(spacing: 6) {
            Button {
                onPick(package)
            } label: {
                HStack(spacing: 8) {
                    AppIconBadge(
                        appHash: CborCodec.appHash16(package),
                        epoch: iconEpoch,
                        size: 22
                    )
                    VStack(alignment: .leading, spacing: 0) {
                        Text(label)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if let subtitle {
                            Text(subtitle)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(PickerRowButtonStyle())

            if let onTogglePin {
                Button {
                    onTogglePin(package)
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isPinned ? Color.accentColor : Color.secondary.opacity(0.6))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isPinned ? "Unpin \(label)" : "Pin \(label) to top mirrored")
                .accessibilityLabel(isPinned ? "Unpin \(label)" : "Pin \(label)")
            }
        }
        .padding(.horizontal, 6)
    }

    private func formattedCount(_ count: Int, isPinned: Bool) -> String? {
        if count > 0 {
            return count == 1 ? "1 open" : "\(count) opens"
        }
        return isPinned ? "Pinned" : nil
    }
}

private struct PickerRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.001))
            )
            .contentShape(Rectangle())
    }
}
