import SwiftUI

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
