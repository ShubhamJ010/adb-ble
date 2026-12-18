import SwiftUI

/// Pill companion button to `ScrcpyLaunchTile`: opens a popup list with the
/// current/last app under Opened and the phone's 10 most-used apps
/// (ranked by Android usage stats, not notification interactions) below it.
struct MirrorAppPickerButton: View {
    let pinnedPackage: String?
    let pinnedLabel: String?
    let usedApps: [PhoneUsedApp]
    let iconEpoch: Int
    let isEnabled: Bool
    var theme: PhoneTheme? = nil
    let onPick: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isPresented = false
    @State private var isHovered = false

    var body: some View {
        // Proper MD3 tonal pairing using only PhoneTheme roles:
        // - Dark mode: deep saturated tone-40 container (`primaryColor`) with
        //   bright tone-80/90 icon (`primaryDarkColor` / `primaryContainerColor`).
        // - Light mode: soft tone-90 container (`primaryContainerColor`) with
        //   deep tone-40 icon (`primaryColor` / `tertiaryColor`).
        let deepPrimary = theme?.primaryColor ?? .accentColor
        let brightPrimary = theme?.primaryDarkColor ?? theme?.primaryColor ?? .accentColor
        let lightContainer = theme?.primaryContainerColor ?? theme?.primaryColor ?? .accentColor
        let accentDots = theme?.tertiaryColor ?? theme?.secondaryColor ?? deepPrimary

        let containerTint = colorScheme == .dark ? deepPrimary : lightContainer
        let symbolFrame = colorScheme == .dark ? brightPrimary : deepPrimary
        let symbolDots = colorScheme == .dark ? lightContainer : accentDots
        let rimColor = colorScheme == .dark ? brightPrimary : deepPrimary

        Button {
            isPresented.toggle()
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
        .accessibilityHint("Shows the opened app and the phone's 10 most-used apps")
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

private struct MirrorAppPickerList: View {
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
                sectionHeader("Opened", systemImage: "app.fill")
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
