import SwiftUI

struct SetupPrimaryButton: View {
    let title: String
    var isLoading = false
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(title)
                    .lineLimit(1)
            }
        }
        .buttonStyle(SetupLiquidPrimaryButtonStyle())
        .keyboardShortcut(.defaultAction)
        .disabled(!isEnabled || isLoading)
        .accessibilityLabel(title)
        .accessibilityValue(isLoading ? "Working" : "")
    }
}
