import AppKit

/// Where a floating menu bar pill sits: centred under the status item, tucked
/// `gap` below the menu bar. Both the call pill and the transfer pill place
/// themselves through this one rule, so they can never drift apart — a wide
/// pill hides a few points of error, a small chip does not.
enum MenuBarPillPlacement {
    /// Distance from the menu bar's bottom edge to the pill's top edge.
    static let gap: CGFloat = 6
    /// Transparent room around the pill for its entrance slide and glass edge.
    static let bleed: CGFloat = 14
    /// Keep the pill off the screen edge when the item is near it.
    static let edge: CGFloat = 8

    /// - Parameters:
    ///   - anchor: the status item button's frame in screen coordinates.
    ///   - canvas: the transparent panel size; the pill is centred inside it.
    ///   - visibleWidth: the width of the pill itself for this phase.
    ///   - topInset: extra vertical room when another pill is above.
    static func frame(
        anchor: NSRect?,
        canvas: CGSize,
        visibleWidth: CGFloat,
        topInset: CGFloat = 0
    ) -> NSRect {
        let fallback = NSScreen.main?.visibleFrame ?? .zero
        guard let anchor else {
            return NSRect(
                x: fallback.midX - canvas.width / 2,
                y: fallback.maxY - canvas.height - gap + bleed,
                width: canvas.width,
                height: canvas.height
            )
        }

        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? fallback

        let pillLeft = min(
            max(anchor.midX - visibleWidth / 2, visible.minX + edge),
            visible.maxX - visibleWidth - edge
        )
        let origin = NSPoint(
            x: pillLeft - (canvas.width - visibleWidth) / 2,
            y: min(
                max(anchor.minY - gap - topInset + bleed - canvas.height, visible.minY + edge),
                visible.maxY - canvas.height - edge
            )
        )
        return NSRect(origin: origin, size: canvas)
    }

    /// Top middle of the active display (below the menu bar), used for the
    /// file-sharing pill while a call pill occupies the status item slot.
    static func topCenter(anchor: NSRect?, canvas: CGSize) -> NSRect {
        let screen = anchor.flatMap { rect in
            NSScreen.screens.first { $0.frame.intersects(rect) }
        } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        return NSRect(
            x: visible.midX - canvas.width / 2,
            y: visible.maxY - canvas.height - edge,
            width: canvas.width,
            height: canvas.height
        )
    }
}
