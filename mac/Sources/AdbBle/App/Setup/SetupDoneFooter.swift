import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SetupDoneFooter: View {
    let setup: SetupCoordinator
    let link: SetupLinkStatus
    let onReconnectLink: () -> Void

    var body: some View {
        SetupFooter {
            if link.canReconnectLink {
                SetupSecondaryButton(
                    title: link.reconnecting ? "Connecting…" : "Connect Bluetooth",
                    isLoading: link.reconnecting,
                    action: onReconnectLink
                )
            }
            SetupSecondaryButton(title: "Set Up Another Phone") {
                setup.presentAddPhone()
            }
            Spacer(minLength: 0)
            SetupPrimaryButton(title: "Done") {
                setup.finish()
            }
        }
    }
}
