import SwiftUI

/// Squircle corner radius for compact action buttons.
private let actionCornerRadius: CGFloat = 11

// MARK: - Native glass

/// Native Liquid Glass on macOS 26+. Earlier macOS gets a material fallback.
/// Reduce Transparency swaps glass for a quiet primary tint.
struct SetupGlassModifier<S: InsettableShape>: ViewModifier {
    let tint: Color?
    var tintOpacity: Double = 0.28
    var interactive = false
    let shape: S

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color.primary.opacity(0.06), in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.7))
        } else if #available(macOS 26.0, *) {
            let base: Glass = tint.map { .regular.tint($0.opacity(tintOpacity)) } ?? .regular
            content.glassEffect(interactive ? base.interactive() : base, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.8))
        }
    }
}

extension View {
    func setupGlass<S: InsettableShape>(
        tint: Color? = nil,
        tintOpacity: Double = 0.28,
        interactive: Bool = false,
        in shape: S
    ) -> some View {
        modifier(SetupGlassModifier(tint: tint, tintOpacity: tintOpacity, interactive: interactive, shape: shape))
    }

    /// Native glass button style with a squircle border on macOS 26+.
    @ViewBuilder
    func setupGlassButtonStyle(_ shape: ButtonBorderShape = .roundedRectangle(radius: actionCornerRadius)) -> some View {
        if #available(macOS 26.0, *) {
            buttonStyle(.glass).buttonBorderShape(shape)
        } else {
            buttonStyle(.bordered).buttonBorderShape(shape)
        }
    }
}

/// Translucent blue liquid-glass primary button style matching the tinted glass
/// rim aesthetic (bright tinted label, crisp top/bottom specular border).
private struct SetupLiquidPrimaryButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = actionCornerRadius

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let isDark = colorScheme == .dark
        let labelColor = isDark
            ? Color(red: 0.68, green: 0.86, blue: 1.0)
            : Color.accentColor
        let rim = LinearGradient(
            stops: [
                .init(color: Color.accentColor.opacity(isDark ? 0.62 : 0.45), location: 0.0),
                .init(color: Color.white.opacity(isDark ? 0.28 : 0.55), location: 0.14),
                .init(color: Color.accentColor.opacity(isDark ? 0.22 : 0.18), location: 0.5),
                .init(color: Color.accentColor.opacity(isDark ? 0.55 : 0.38), location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )

        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(labelColor)
            .padding(.horizontal, 14)
            .frame(minHeight: 32)
            .background {
                if reduceTransparency {
                    shape.fill(Color.accentColor.opacity(isDark ? 0.30 : 0.16))
                } else {
                    shape.fill(Color.accentColor.opacity(configuration.isPressed ? (isDark ? 0.36 : 0.24) : (isDark ? 0.22 : 0.14)))
                }
            }
            .setupGlass(
                tint: .accentColor,
                tintOpacity: isDark ? 0.30 : 0.20,
                interactive: true,
                in: shape
            )
            .overlay(shape.strokeBorder(rim, lineWidth: 0.9))
            .shadow(color: Color.accentColor.opacity(isDark ? 0.22 : 0.12), radius: 6, y: 2)
            .opacity(isEnabled ? (configuration.isPressed ? 0.92 : 1.0) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Panel surface: one native glass layer for the whole wizard. Reduce
/// Transparency uses the solid window color; earlier macOS uses a material.
struct SetupPanelBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SetupWizardLayout.cornerRadius, style: .continuous)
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

// MARK: - Timeline

/// Five-step timeline: labeled glass nodes, a sliding accent glow on the
/// current step, and connectors that fill as steps pass.
struct SetupStepRail: View {
    let step: SetupStep
    @Namespace private var activeNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(SetupStep.allCases) { item in
                column(for: item)
                if item != SetupStep.allCases.last {
                    connector(after: item)
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .animation(reduceMotion ? nil : .snappy(duration: 0.34), value: step)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Setup progress")
        .accessibilityValue("Step \(step.rawValue + 1) of \(SetupStep.allCases.count): \(step.title)")
    }

    private func column(for item: SetupStep) -> some View {
        let isCurrent = item == step
        let isDone = item.rawValue < step.rawValue
        return VStack(spacing: 4) {
            ZStack {
                if isCurrent {
                    Circle()
                        .fill(Color.accentColor.opacity(0.16))
                        .frame(width: 34, height: 34)
                        .matchedGeometryEffect(id: "setupStepGlow", in: activeNamespace)
                }
                node(for: item, isCurrent: isCurrent, isDone: isDone)
            }
            .frame(width: 34, height: 30)

            Text(label(for: item))
                .font(.caption2.weight(isCurrent ? .semibold : .regular))
                .foregroundStyle(isCurrent ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .fixedSize()
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .help(item.title)
    }

    private func node(for item: SetupStep, isCurrent: Bool, isDone: Bool) -> some View {
        Image(systemName: isDone ? "checkmark" : item.symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(isCurrent || isDone ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            .symbolReplaceTransition()
            .symbolEffect(.bounce, value: isCurrent)
            .frame(width: 26, height: 26)
            .setupGlass(
                tint: isCurrent || isDone ? .accentColor : nil,
                tintOpacity: isCurrent ? 0.30 : 0.18,
                in: Circle()
            )
    }

    private func connector(after item: SetupStep) -> some View {
        let filled = item.rawValue < step.rawValue
        return Capsule()
            .fill(filled ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.12))
            .frame(width: 12, height: 2)
            .padding(.top, 14)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: step)
    }

    private func label(for item: SetupStep) -> String {
        switch item {
        case .welcome: return "Welcome"
        case .connect: return "Connect"
        case .install: return "Install"
        case .preferences: return "Options"
        case .done: return "Done"
        }
    }
}

// MARK: - Emblem

/// Glass orb for the step symbol. Pulses only while work is in flight.
struct SetupEmblem: View {
    let symbol: String
    var tint: Color = .accentColor
    var isActive = false
    var size: CGFloat = 52
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.38, weight: .semibold))
            .foregroundStyle(tint)
            .symbolReplaceTransition()
            .symbolEffect(.bounce, value: symbol)
            .symbolEffect(.pulse, options: .repeating, isActive: isActive && !reduceMotion)
            .frame(width: size, height: size)
            .setupGlass(tint: tint, tintOpacity: 0.24, in: Circle())
            .accessibilityHidden(true)
    }
}

// MARK: - Footer

/// Pinned footer bar: secondary actions on the left, primary action on the right.
struct SetupFooter<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            Divider()
                .opacity(0.6)
            HStack(spacing: 8) {
                content
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

// MARK: - Cards and rows

/// Quiet grouped surface inside the glass panel. Plain fill, so it never nests
/// glass inside glass.
struct SetupCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(spacing: 0) {
            content
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        .background(Color.primary.opacity(0.05), in: shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7))
    }
}

struct SetupCardDivider: View {
    var body: some View {
        Divider()
            .opacity(0.5)
            .padding(.vertical, 0.5)
    }
}

/// One row inside a `SetupCard`: title, optional tooltip and subtitle, control.
struct SetupRow<Control: View>: View {
    let title: String
    var subtitle: String? = nil
    var tooltip: String? = nil
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if let tooltip, !tooltip.isEmpty {
                        HelpTooltip(tooltip: tooltip, title: title, tint: .secondary)
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control
        }
        .frame(minHeight: 36)
        .padding(.vertical, 6)
    }
}

// MARK: - Buttons

/// Compact primary action with a translucent blue liquid-glass border.
struct SetupPrimaryButton: View {
    let title: String
    var isLoading = false
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(title)
                    .lineLimit(1)
            }
        }
        .buttonStyle(SetupLiquidPrimaryButtonStyle())
        .keyboardShortcut(.defaultAction)
        .disabled(!isEnabled || isLoading)
        .accessibilityLabel(title)
        .accessibilityValue(isLoading ? "Working" : "")
    }
}

/// Compact secondary action with a squircle glass border.
struct SetupSecondaryButton: View {
    let title: String
    var systemImage: String? = nil
    var isLoading = false
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else if let systemImage {
                    Image(systemName: systemImage)
                }
                Text(title)
                    .lineLimit(1)
            }
        }
        .setupGlassButtonStyle()
        .controlSize(.large)
        .disabled(!isEnabled || isLoading)
        .accessibilityValue(isLoading ? "Working" : "")
    }
}

/// Small glass button for inline actions (pair, connect, reconfigure).
struct SetupInlineButton: View {
    let title: String
    var systemImage: String? = nil
    var isLoading = false
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                } else if let systemImage {
                    Image(systemName: systemImage)
                }
                Text(title)
                    .lineLimit(1)
            }
        }
        .setupGlassButtonStyle(.roundedRectangle(radius: 8))
        .controlSize(.regular)
        .disabled(!isEnabled || isLoading)
        .accessibilityLabel(title)
    }
}

// MARK: - Status

/// One work-status line under a button. Keeps its place as the state changes.
struct SetupActivityLine: View {
    let activity: SetupCoordinator.Activity

    var body: some View {
        if let message = activity.message {
            HStack(alignment: .top, spacing: 6) {
                icon
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.opacity)
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch activity {
        case .working:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 12, height: 12)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
                .symbolReplaceTransition()
        case .failure:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
                .symbolReplaceTransition()
        case .idle:
            EmptyView()
        }
    }

    private var color: Color {
        switch activity {
        case .failure: return .orange
        case .success, .working, .idle: return .secondary
        }
    }
}

/// Numbered instruction row for the connect step.
struct SetupInstructionRow: View {
    let index: Int
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(index)")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(Color.primary.opacity(0.07), in: Circle())
                .accessibilityHidden(true)

            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Quiet inline note with an SF Symbol.
struct SetupNote: View {
    let text: String
    var symbol: String = "info.circle"
    var tint: Color = .secondary

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Live Bluetooth link and ADB rows inside a card.
struct SetupLinkCard: View {
    let link: SetupLinkStatus
    var showAdb = true

    var body: some View {
        SetupCard {
            linkRow(
                symbol: "antenna.radiowaves.left.and.right",
                title: "Bluetooth link",
                value: link.linkText,
                tone: link.linkTone
            )
            if showAdb {
                SetupCardDivider()
                linkRow(symbol: "cable.connector", title: "ADB", value: link.adbText, tone: link.adbTone)
            }
        }
    }

    private func linkRow(symbol: String, title: String, value: String, tone: SetupLinkStatus.Tone) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(title)
                .font(.body.weight(.medium))
            Spacer(minLength: 6)
            Circle()
                .fill(color(for: tone))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(minHeight: 28)
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value)")
    }

    private func color(for tone: SetupLinkStatus.Tone) -> Color {
        switch tone {
        case .good: return .green
        case .waiting: return .orange
        case .off: return .red
        }
    }
}

/// Attached phone row with its serial and readiness.
struct SetupDeviceRow: View {
    let device: AdbDevice
    let isRegistered: Bool
    var isSelected = true
    var isSelectable = false
    var onSelect: (() -> Void)? = nil

    var body: some View {
        Group {
            if let onSelect, isSelectable {
                Button(action: onSelect) {
                    rowBody
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(device.displayName), \(isRegistered ? "set up" : "ready")")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            } else {
                rowBody
                    .accessibilityElement(children: .combine)
            }
        }
    }

    private var rowBody: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let highlighted = isSelectable && isSelected
        return HStack(spacing: 10) {
            Image(systemName: "iphone.gen3")
                .font(.body)
                .foregroundStyle(isSelected ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                Text(device.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(device.serial)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            HStack(spacing: 5) {
                Circle()
                    .fill(isRegistered ? Color.secondary : Color.green)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(isRegistered ? "Set up" : "Ready")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if isSelectable {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            highlighted ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                highlighted ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.08),
                lineWidth: highlighted ? 1 : 0.7
            )
        )
        .contentShape(shape)
    }
}
