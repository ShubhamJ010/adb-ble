import SwiftUI

enum ShizukuHelpContent {
    static let setup = "Wireless ADB port fetch and privileged background clipboard access need a live Shizuku-compatible API (Shizuku or Sui). Recommended: thedjchi Shizuku fork — Watchdog restarts it, it can start on boot, and TCP mode keeps it alive. Use Install Shizuku here (or 'adbble shizuku' in a terminal) to download and start it over ADB, then allow AdbBle if the phone asks. BLE stays available without it. With Display over other apps, manual Pull and Push use a focus fallback; Quick Tile, Share, and screenshot sync can work without Shizuku."
    static let availability = "Install and start Shizuku (recommended thedjchi fork) or Sui, then allow AdbBle. Wireless ADB and privileged background clipboard access need a live Shizuku-compatible API; BLE still works without it."
}

struct HelpTooltip: View {
    let tooltip: String
    var title: String? = nil
    var tint: Color = .white.opacity(0.88)
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .padding(2)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title.map { "More information about \($0)" } ?? "More information")
        .accessibilityHint("Show details")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 6) {
                if let title {
                    Text(title)
                        .font(.headline)
                }
                Text(tooltip)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(width: 260, alignment: .leading)
        }
    }
}

/// Reusable status badge with the same click-to-open popover behavior as HelpTooltip.
struct StatusHelpBadge<Trigger: Equatable>: View {
    let systemImage: String
    let tint: Color
    let tooltip: String
    var title: String? = nil
    var size: CGFloat = 20
    var symbolSize: CGFloat = 9
    var tintOpacity: Double = 0.36
    var trigger: Trigger

    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            LiquidGlassCircleSymbolBadge(
                systemImage: systemImage,
                tint: tint,
                size: size,
                symbolSize: symbolSize,
                tintOpacity: tintOpacity,
                trigger: trigger
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title.map { "More information about \($0)" } ?? "More information")
        .accessibilityHint("Show details")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 6) {
                if let title {
                    Text(title)
                        .font(.headline)
                }
                Text(tooltip)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(width: 260, alignment: .leading)
        }
    }
}
