import AppKit
import SwiftUI

/// Shared release-notes panel geometry for the view and window controller.
enum WhatsNewLayout {
    static let width: CGFloat = 680
    static let preferredHeight: CGFloat = 720
    static let minimumHeight: CGFloat = 240
    static let screenMargin: CGFloat = 32
    static let cornerRadius: CGFloat = 28

    /// Clamps the preferred height to the screen's visible frame, leaving a
    /// margin above and below so the footer stays reachable on short displays.
    static func height(visibleHeight: CGFloat) -> CGFloat {
        guard visibleHeight > 0 else { return preferredHeight }
        let available = visibleHeight - screenMargin * 2
        return max(minimumHeight, min(preferredHeight, available))
    }
}

/// Borderless Liquid Glass release-notes window shown once after each update.
struct WhatsNewView: View {
    let release: WhatsNewRelease
    let version: String
    var height: CGFloat = WhatsNewLayout.preferredHeight
    var onClose: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 28)
                .padding(.top, 22)
                .padding(.bottom, 16)

            Divider()
                .opacity(0.6)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(release.sections) { section in
                        sectionView(section)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
                .opacity(0.6)

            footer
                .padding(.horizontal, 28)
                .padding(.vertical, 16)
        }
        .frame(width: WhatsNewLayout.width, height: height, alignment: .top)
        .background(WhatsNewGlassBackground())
        .clipShape(RoundedRectangle(cornerRadius: WhatsNewLayout.cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WhatsNewLayout.cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8)
        )
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.accentColor.opacity(0.14))
                .frame(width: 44, height: 44)
                .overlay(
                    Image(systemName: "bolt.horizontal.fill")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text("WHAT'S NEW")
                    .font(.caption2.weight(.semibold))
                    .tracking(1.4)
                    .foregroundStyle(Color.accentColor)
                Text(headline)
                    .font(.title2.weight(.bold))
                    .lineLimit(2)
                Text("Android as a dumb BLE peripheral for Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(SetupWindowDragArea())

            HStack(spacing: 8) {
                Text("v\(version)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.06), in: Capsule(style: .continuous))
                    .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7))

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .frame(width: 24, height: 24)
                }
                .setupGlassButtonStyle(.circle)
                .controlSize(.large)
                .help("Close")
                .accessibilityLabel("Close What's New")
            }
        }
    }

    private var headline: String {
        release.isUnreleased ? "Fresh in AdbBle" : "AdbBle \(release.title)"
    }

    // MARK: - Sections

    private func sectionView(_ section: WhatsNewSection) -> some View {
        let tint = tint(for: section.kind)
        return VStack(alignment: .leading, spacing: 8) {
            Text(section.kind.rawValue.uppercased())
                .font(.caption2.weight(.semibold))
                .tracking(1.2)
                .foregroundStyle(tint)
                .padding(.leading, 2)

            VStack(spacing: 0) {
                ForEach(Array(section.entries.enumerated()), id: \.element.id) { index, entry in
                    entryRow(entry, number: index + 1, tint: tint)
                    if index < section.entries.count - 1 {
                        Divider()
                            .opacity(0.5)
                            .padding(.leading, 46)
                    }
                }
            }
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
            )
        }
    }

    private func entryRow(_ entry: WhatsNewEntry, number: Int, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .background(Circle().fill(tint.opacity(0.13)))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                if !entry.lead.isEmpty {
                    Text(entry.lead)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(attributed(entry.detail))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    private func attributed(_ detail: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: detail, options: options)) ?? AttributedString(detail)
    }

    private func tint(for kind: WhatsNewSection.Kind) -> Color {
        switch kind {
        case .breaking: return .orange
        case .features: return .accentColor
        case .fixes: return .green
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            Text(release.date.map { "\(release.title) · \($0)" } ?? "Latest changes")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            KeyHint("Esc")
            Button(action: onClose) {
                Text("Got it")
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, 18)
                    .frame(minHeight: 36)
            }
            .buttonStyle(WhatsNewPrimaryButtonStyle())
            .keyboardShortcut(.defaultAction)
        }
    }

    private struct KeyHint: View {
        let text: String
        init(_ text: String) { self.text = text }

        var body: some View {
            Text(text)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.7))
        }
    }
}

private struct WhatsNewPrimaryButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let isDark = colorScheme == .dark
        return configuration.label
            .foregroundStyle(isDark ? Color(red: 0.68, green: 0.86, blue: 1.0) : Color.accentColor)
            .background(Color.accentColor.opacity(configuration.isPressed ? 0.22 : 0.13), in: shape)
            .overlay(shape.strokeBorder(Color.accentColor.opacity(isDark ? 0.55 : 0.40), lineWidth: 0.9))
            .opacity(isEnabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct WhatsNewGlassBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: WhatsNewLayout.cornerRadius, style: .continuous)
        if reduceTransparency {
            shape.fill(Color(nsColor: .windowBackgroundColor))
        } else if #available(macOS 26.0, *) {
            Rectangle()
                .fill(.clear)
                .glassEffect(.regular, in: shape)
        } else {
            shape
                .fill(.ultraThinMaterial)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.8))
        }
    }
}
