import SwiftUI

/// Squircle corner radius for compact action buttons.
struct SetupStepRail: View {
    let step: SetupStep
    @Namespace var activeNamespace
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(SetupStep.allCases) { item in
                column(for: item)
                if item != SetupStep.allCases.last {
                    connector(after: item)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .animation(reduceMotion ? nil : .snappy(duration: 0.34), value: step)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Setup progress")
        .accessibilityValue("Step \(step.rawValue + 1) of \(SetupStep.allCases.count): \(step.title)")
    }

    func column(for item: SetupStep) -> some View {
        let isCurrent = item == step
        let isDone = item.rawValue < step.rawValue
        return VStack(spacing: 5) {
            ZStack {
                if isCurrent {
                    Circle()
                        .fill(Color.accentColor.opacity(0.16))
                        .frame(width: 38, height: 38)
                        .matchedGeometryEffect(id: "setupStepGlow", in: activeNamespace)
                }
                node(for: item, isCurrent: isCurrent, isDone: isDone)
            }
            .frame(width: 38, height: 32)

            Text(label(for: item))
                .font(.caption.weight(isCurrent ? .semibold : .regular))
                .foregroundStyle(isCurrent ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .fixedSize()
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .help(item.title)
    }

    func node(for item: SetupStep, isCurrent: Bool, isDone: Bool) -> some View {
        Image(systemName: isDone ? "checkmark" : item.symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(isCurrent || isDone ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            .symbolReplaceTransition()
            .symbolEffect(.bounce, value: isCurrent)
            .frame(width: 30, height: 30)
            .setupGlass(
                tint: isCurrent || isDone ? .accentColor : nil,
                tintOpacity: isCurrent ? 0.30 : 0.18,
                in: Circle()
            )
    }

    func connector(after item: SetupStep) -> some View {
        let filled = item.rawValue < step.rawValue
        return Capsule()
            .fill(filled ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.12))
            .frame(width: 20, height: 2)
            .padding(.top, 16)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: step)
    }

    func label(for item: SetupStep) -> String {
        switch item {
        case .welcome: return "Welcome"
        case .connect: return "Connect"
        case .install: return "Install"
        case .preferences: return "Options"
        case .done: return "Done"
        }
    }
}
