import SwiftUI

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
