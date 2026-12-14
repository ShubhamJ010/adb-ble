import SwiftUI

extension View {
    /// Smoothly morphs SF Symbols on change (Magic Replace on macOS 15+, standard replace on macOS 14).
    @ViewBuilder
    func symbolReplaceTransition() -> some View {
        if #available(macOS 15.0, *) {
            self.contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
        } else {
            self.contentTransition(.symbolEffect(.replace))
        }
    }

    /// Applies native Liquid Glass on macOS 26+ with a translucent material fallback on earlier OSes.
    @ViewBuilder
    func liquidGlass<S: InsettableShape>(
        tint: Color? = nil,
        tintOpacity: Double = 0.22,
        interactive: Bool = false,
        clear: Bool = false,
        in shape: S,
        fallbackMaterial: Material = .ultraThinMaterial
    ) -> some View {
        if #available(macOS 26.0, *) {
            let baseGlass: Glass = clear ? .clear : .regular
            let tinted = tint.map { baseGlass.tint($0.opacity(tintOpacity)) } ?? baseGlass
            self.glassEffect(interactive ? tinted.interactive() : tinted, in: shape)
        } else {
            let strokeTint = tint ?? .white
            self
                .background(fallbackMaterial, in: shape)
                .background((tint ?? .clear).opacity(tintOpacity * 0.45), in: shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                strokeTint.opacity(tint == nil ? 0.24 : 0.40),
                                strokeTint.opacity(tint == nil ? 0.06 : 0.12),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
                )
                .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
        }
    }

    /// Attaches a `glassEffectID` on macOS 26+ for coordinated `GlassEffectContainer` transitions.
    @ViewBuilder
    func liquidGlassID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }

    /// Uses native Liquid Glass matched-geometry morphing on macOS 26+ and a subtle scale-opacity fallback earlier.
    @ViewBuilder
    func liquidGlassMatchedTransition() -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffectTransition(.matchedGeometry)
        } else {
            self.transition(.scale(scale: 0.90, anchor: .leading).combined(with: .opacity))
        }
    }
}

/// Groups sibling Liquid Glass surfaces in a shared `GlassEffectContainer` on macOS 26+.
struct GlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: Content

    init(spacing: CGFloat = 8, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

/// Circular Liquid Glass orb housing an SF Symbol that morphs smoothly between states.
struct LiquidGlassCircleSymbolBadge<Trigger: Equatable>: View {
    let systemImage: String
    let tint: Color
    var size: CGFloat = 36
    var symbolSize: CGFloat = 17
    var symbolWeight: Font.Weight = .semibold
    var tintOpacity: Double = 0.44
    var isPulsing: Bool = false
    let trigger: Trigger

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: symbolSize, weight: symbolWeight))
            .foregroundStyle(tint)
            .symbolReplaceTransition()
            .symbolEffect(.pulse, options: .repeating, isActive: isPulsing && !reduceMotion)
            .frame(width: size, height: size)
            .background {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [tint.opacity(0.22), tint.opacity(0.10), tint.opacity(0.03)],
                            center: .center,
                            startRadius: 1,
                            endRadius: size * 0.52
                        )
                    )
            }
            .liquidGlass(tint: tint, tintOpacity: tintOpacity, in: Circle())
            .animation(
                reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.65),
                value: trigger
            )
    }
}
