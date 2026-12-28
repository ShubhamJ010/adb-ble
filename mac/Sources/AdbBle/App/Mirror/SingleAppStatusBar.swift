import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI

struct SingleAppStatusBar: View {
    let title: String
    let topEdgeColor: MirrorTopEdgeColor?
    let onExitSingleApp: (() -> Void)?

    @State var isHovered = false

    var body: some View {
        let bg = topEdgeColor.map { Color(red: $0.red, green: $0.green, blue: $0.blue) } ?? Color.black
        let isLight = (topEdgeColor?.luminance ?? 0) > 0.55
        let fg = isLight ? Color.black.opacity(0.72) : Color.white.opacity(0.78)
        ZStack {
            bg
            // Hover swaps the app name for the reset action; click resets.
            let label = Text(isHovered && onExitSingleApp != nil
                ? "RESET TO MIRROR MODE" : title.uppercased())
                .font(.system(size: 9.5, weight: .semibold))
                .tracking(1.1)
                .foregroundStyle(fg)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 26)
            if let onExitSingleApp {
                Button(action: onExitSingleApp) { label }
                    .buttonStyle(.plain)
                    .help("Reset to mirror mode")
                    .accessibilityLabel("Reset to mirror mode")
            } else {
                label
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .animation(.easeOut(duration: 0.25), value: topEdgeColor)
    }
}
