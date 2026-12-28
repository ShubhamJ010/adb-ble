import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SetupWelcomeStep: View {
    let features: [(symbol: String, title: String, detail: String, tint: Color)] = [
        ("doc.on.clipboard.fill", "Clipboard", "Copy text, links and images both ways", .blue),
        ("bell.badge.fill", "Notifications", "Calls, messages and media on the Mac", .orange),
        ("cable.connector", "Wireless ADB", "Install and debug without touching the phone", .green)
    ]

    var body: some View {
        VStack(spacing: 14) {
            hero

            HStack(alignment: .top, spacing: 10) {
                ForEach(features, id: \.title) { feature in
                    featureCard(feature.symbol, feature.title, feature.detail, feature.tint)
                }
            }

            HStack(alignment: .top, spacing: 10) {
                SetupNote(
                    text: "Connect the phone with a USB cable or Wireless debugging on the same Wi-Fi.",
                    symbol: "cable.connector",
                    tint: .accentColor
                )
                .frame(maxWidth: .infinity, alignment: .top)

                shizukuNote
                    .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity)
    }

    var hero: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 7) {
                Text("WELCOME")
                    .font(.caption2.weight(.semibold))
                    .tracking(1.3)
                    .foregroundStyle(Color.accentColor)
                Text("Your Android, as a dumb BLE peripheral for Mac.")
                    .font(.system(size: 24, weight: .bold))
                    .lineSpacing(1)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Native screen mirror, Finder WebDAV with rclone, clipboard, media and notification sync. Fast and efficient.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            SetupWelcomeArt()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .background(
            Color.accentColor.opacity(0.09),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.20), lineWidth: 0.8)
        )
    }

    func featureCard(_ symbol: String, _ title: String, _ detail: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
            Text(title)
                .font(.callout.weight(.semibold))
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 114, alignment: .topLeading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
        )
        .accessibilityElement(children: .combine)
    }

    var shizukuNote: some View {
        HStack(alignment: .top, spacing: 7) {
            HelpTooltip(tooltip: ShizukuHelpContent.setup, title: "Shizuku setup", tint: .secondary)
            Text("Wireless ADB needs Shizuku or Sui. Bluetooth works without it.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
