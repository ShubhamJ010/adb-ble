import AppKit
import Observation
import SwiftUI

struct MacShareEndpointRow: View {
    let endpointURL: String?
    /// Bare LAN IP. File-manager forms take hostname and port in separate
    /// fields (Material Files rejects a full URL there), so Copy host
    /// copies the IP alone; the port stays visible in endpointURL above.
    let hostIP: String?
    let errorText: String?
    let password: String
    let isGattConnected: Bool
    let onSendToPhone: () -> Void

    @State var copiedHost = false
    @State var copiedPass = false

    var canSend: Bool { endpointURL != nil && isGattConnected }

    var statusText: String {
        endpointURL ?? errorText ?? (isGattConnected ? "Starting server..." : "Phone not connected.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(statusText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                Button("Send to phone") { onSendToPhone() }
                    .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                    .frame(maxWidth: .infinity)
                    .disabled(!canSend)
                    .help("Send the address and password to the phone over Bluetooth")

                Button(copiedHost ? "Copied" : "Copy host") { copy(hostIP, isPass: false) }
                    .buttonStyle(FlowActionButtonStyle(tint: copiedHost ? .green : .secondary))
                    .frame(maxWidth: .infinity)
                    .disabled(hostIP == nil)
                    .help("Bare IP for the Hostname field. Port is in the address above.")

                Button(copiedPass ? "Copied" : "Copy password") { copy(password, isPass: true) }
                    .buttonStyle(FlowActionButtonStyle(tint: copiedPass ? .green : .secondary))
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 8)
    }

    func copy(_ value: String?, isPass: Bool) {
        guard let value else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        if isPass { copiedPass = true } else { copiedHost = true }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if isPass { copiedPass = false } else { copiedHost = false }
        }
    }
}
