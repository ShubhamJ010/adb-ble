import SwiftUI

struct HelpTooltip: View {
    let tooltip: String
    var title: String? = nil
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))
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
