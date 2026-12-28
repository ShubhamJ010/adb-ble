import AppKit
import Observation
import SwiftUI

extension View {
    func widgetCardSurface(tint: Color? = nil, cornerRadius: CGFloat = 14) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background {
                ZStack {
                    Color.primary.opacity(0.04)
                    if let tint {
                        SurfaceRadialGlow(color: tint, isActive: true)
                    }
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
    }

    /// Standard padded widget row shell matching `MediaWidgetView`.
    func widgetCardRow(tint: Color) -> some View {
        self
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .widgetCardSurface(tint: tint)
    }

    /// Hover-paused auto-dismiss TTL shared by completion and error widgets.
    func autoDismiss(after delay: TimeInterval?, key: AnyHashable, onDismiss: (() -> Void)?) -> some View {
        modifier(AutoDismissModifier(delay: delay, key: key, onDismiss: onDismiss))
    }
}
