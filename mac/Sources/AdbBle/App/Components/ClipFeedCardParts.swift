import AppKit
import SwiftUI

struct ExpandableClipText: View {
    let text: String
    let font: Font
    let collapsedLines: Int
    let expandedLines: Int
    let isExpanded: Bool

    @State private var collapsedHeight: CGFloat = 0
    @State private var expandedHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var canExpand: Bool {
        collapsedHeight > 0 && expandedHeight > collapsedHeight + 0.5
    }

    private var showExpanded: Bool {
        isExpanded && canExpand
    }

    private var targetHeight: CGFloat? {
        guard canExpand else { return nil }
        return showExpanded ? expandedHeight : collapsedHeight
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Probe full expanded height at the exact proposed width without
            // affecting the collapsed layout size.
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: 0)
                .background(alignment: .topLeading) {
                    textView(lines: expandedLines)
                        .hidden()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .background(heightReader(ExpandedHeightKey.self))
                }

            textView(lines: collapsedLines)
                .transaction { $0.animation = nil }
                .opacity(showExpanded ? 0 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: showExpanded)
                .background(heightReader(CollapsedHeightKey.self))

            if canExpand {
                textView(lines: expandedLines)
                    .transaction { $0.animation = nil }
                    .opacity(showExpanded ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: showExpanded)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: targetHeight, alignment: .top)
        .clipped()
        .onPreferenceChange(CollapsedHeightKey.self) { height in
            guard height > 0, abs(collapsedHeight - height) > 0.5 else { return }
            collapsedHeight = height
        }
        .onPreferenceChange(ExpandedHeightKey.self) { height in
            guard height > 0, abs(expandedHeight - height) > 0.5 else { return }
            expandedHeight = height
        }
    }

    private func textView(lines: Int) -> some View {
        Text(text)
            .font(font)
            .foregroundStyle(.primary)
            .lineLimit(lines)
            .truncationMode(.tail)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heightReader<K: PreferenceKey>(_ key: K.Type) -> some View where K.Value == CGFloat {
        GeometryReader { proxy in
            Color.clear.preference(key: key, value: proxy.size.height)
        }
    }
}

struct CollapsedHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct ExpandedHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct SyncFlowLane: View {
    let tint: Color
    let isLive: Bool
    let isFlashing: Bool
    let isHolding: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let live = isLive && !isHolding
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !live || reduceMotion)) { timeline in
            let elapsed = timeline.date.timeIntervalSinceReferenceDate
            ZStack {
                Capsule()
                    .fill(tint.opacity(isFlashing || isHolding ? 0.6 : 0.18))
                    .frame(height: 2)

                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { index in
                        let phase = isHolding
                            ? (elapsed - Double(index) * 0.45) * (.pi / 0.9)
                            : (elapsed - Double(index) * 0.15) * (.pi / 0.9)
                        let yOffset: CGFloat = (live && !reduceMotion) ? CGFloat(sin(phase)) * 2.0 : 0
                        Circle()
                            .fill(tint)
                            .frame(width: isHolding ? 3.2 : 3, height: isHolding ? 3.2 : 3)
                            .opacity(live ? 1 : isHolding ? 0.5 : 0.35)
                            .offset(y: yOffset)
                    }
                }
            }
            .frame(width: 54, height: 10)
            .scaleEffect(x: isFlashing ? 1.06 : 1, y: 1, anchor: .center)
            .animation(.easeOut(duration: 0.3), value: isFlashing || isHolding)
        }
    }
}

struct ClipCardIconButton: View {
    let systemImage: String
    let tint: Color
    let help: String
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .symbolReplaceTransition()
                .frame(width: 26, height: 26)
                .contentShape(shape)
                .liquidGlass(
                    tint: tint,
                    tintOpacity: isHovered ? 0.30 : 0.16,
                    interactive: true,
                    in: shape
                )
                .shadow(color: isHovered ? tint.opacity(0.35) : .clear, radius: 5)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isHovered)
        .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.70), value: systemImage)
        .help(help)
    }
}
