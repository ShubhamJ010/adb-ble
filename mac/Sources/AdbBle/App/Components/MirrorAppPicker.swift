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
    let usedApps: [PhoneUsedApp]
    let iconEpoch: Int
    let isEnabled: Bool
    var theme: PhoneTheme? = nil
    var onOpen: (() -> Void)? = nil
    let onPick: (String) -> Void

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
            // Same 38pt circle + caption layout as ScrcpyLaunchTile so the
            // two circles (and captions) align side by side.
            VStack(spacing: 3) {
                Image(systemName: "apps.iphone")
                    .font(.system(size: 14, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(
                        isEnabled ? symbolFrame : Color.secondary,
                        isEnabled ? symbolDots : Color.secondary.opacity(0.7)
                    )
                    .frame(width: 38, height: 38)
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
                                    endRadius: 20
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
                    .font(.system(size: 8.5, weight: .medium))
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
                usedApps: usedApps,
                iconEpoch: iconEpoch,
                onPick: { package in
                    isPresented = false
                    onPick(package)
                }
            )
        }
    }
}

/// Compact circular Apps button shown above the peeking corner of a pocketed
/// mirror. Reuses the exact MD3 glass styling and `MirrorAppPickerList` popover.
struct MirrorPocketAppsButton: View {
    @Bindable var model: AppModel
    let side: MirrorPanelController.SnapSide
    let isRevealed: Bool
    let onHoverChanged: (Bool) -> Void
    let onPopoverChanged: (Bool) -> Void
    let onPick: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPresented = false
    @State private var isHovered = false

    var body: some View {
        let palette = MirrorAppPickerPalette(theme: model.phoneTheme, colorScheme: colorScheme)
        let deepPrimary = palette.deepPrimary
        let containerTint = palette.containerTint
        let symbolFrame = palette.symbolFrame
        let symbolDots = palette.symbolDots
        let isEnabled = model.isAdbConnected

        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "apps.iphone")
                .font(.system(size: 13.7, weight: .semibold))
                .symbolRenderingMode(.palette)
                .foregroundStyle(
                    isEnabled ? symbolFrame : Color.secondary,
                    isEnabled ? symbolDots : Color.secondary.opacity(0.7)
                )
                .frame(width: 36, height: 36)
                .liquidGlass(
                    tint: containerTint,
                    tintOpacity: isHovered ? 0.34 : 0.22,
                    interactive: true,
                    clear: true,
                    in: Circle()
                )
                .shadow(
                    color: deepPrimary.opacity(isHovered ? 0.26 : 0.12),
                    radius: isHovered ? 6 : 3, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { hovering in
            isHovered = hovering
            onHoverChanged(hovering)
        }
        .onChange(of: isPresented) { _, presented in
            if presented { model.refreshTopApps() }
            onPopoverChanged(presented)
        }
        .help("Choose an app to open from pocket")
        .opacity(isEnabled ? 1 : 0.48)
        .accessibilityLabel("Choose app to mirror")
        .scaleEffect(isRevealed ? 1.0 : 0.42, anchor: .bottom)
        .offset(y: isRevealed ? 0 : 18)
        .opacity(isRevealed ? 1.0 : 0.0)
        .allowsHitTesting(isRevealed)
        .animation(
            reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.72),
            value: isRevealed
        )
        .popover(
            isPresented: $isPresented,
            arrowEdge: side == .right ? .trailing : .leading
        ) {
            MirrorAppPickerList(
                pinnedPackage: model.mirrorTargetPackage,
                pinnedLabel: model.mirrorTargetLabel,
                usedApps: model.phoneTopUsedApps,
                iconEpoch: model.iconCacheEpoch,
                onPick: { package in
                    isPresented = false
                    onPick(package)
                }
            )
        }
    }
}

struct MirrorAppPickerList: View {
    let pinnedPackage: String?
    let pinnedLabel: String?
    let usedApps: [PhoneUsedApp]
    let iconEpoch: Int
    let onPick: (String) -> Void

    private var mostUsedRows: [PhoneUsedApp] {
        usedApps.filter { $0.package != pinnedPackage }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let pinnedPackage {
                sectionHeader("Last opened", systemImage: "app.fill")
                appRow(
                    package: pinnedPackage,
                    label: pinnedLabel ?? BatteryStatusText.shortAppName(forPackage: pinnedPackage),
                    minutes: nil
                )
                if !mostUsedRows.isEmpty {
                    Divider().padding(.vertical, 4)
                }
            }

            sectionHeader("Most used", systemImage: "chart.bar.fill")
            if mostUsedRows.isEmpty {
                Text("Turn on Usage Access on the phone to list most-used apps.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 4)
            } else {
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(mostUsedRows) { app in
                            appRow(
                                package: app.package,
                                label: app.label,
                                minutes: app.foregroundMinutes
                            )
                        }
                    }
                }
                .frame(height: min(CGFloat(mostUsedRows.count) * 32, 286))
            }
        }
        .padding(10)
        .frame(width: 236)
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

    private func appRow(package: String, label: String, minutes: Int?) -> some View {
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
                    if let minutes, minutes > 0 {
                        Text(formattedMinutes(minutes))
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(PickerRowButtonStyle())
    }

    private func formattedMinutes(_ minutes: Int) -> String {
        let hours = minutes / 60
        let mins = minutes % 60
        return hours > 0 ? "\(hours)h \(mins)m" : "\(mins)m"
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
