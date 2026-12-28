import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SetupConnectFooter: View {
    let setup: SetupCoordinator
    let link: SetupLinkStatus
    let onEnableADB: () -> Void
    let onReconnectLink: () -> Void

    var body: some View {
        SetupFooter {
            SetupSecondaryButton(title: "Check Again", systemImage: "arrow.clockwise") {
                Task { await setup.refreshDevices() }
            }
            Spacer(minLength: 0)
            primaryAction
        }
    }

    @ViewBuilder
    var primaryAction: some View {
        if let device = setup.attachedDevice {
            if setup.attachedIsRegistered && !setup.allowsRegisteredDevice {
                SetupPrimaryButton(title: "Reconfigure \(device.displayName)") {
                    setup.allowsRegisteredDevice = true
                }
            } else {
                SetupPrimaryButton(
                    title: "Continue",
                    isEnabled: setup.canContinueFromConnect,
                    action: setup.continueToInstall
                )
            }
        } else if setup.intent.usesBluetoothInConnect {
            if link.adbReady && link.gattConnected {
                // The cached address may be stale or the phone changed networks.
                // This re-asks the phone for its current IP and port.
                SetupPrimaryButton(title: "Refresh ADB from Phone", action: onEnableADB)
            } else if link.canAskForADB {
                SetupPrimaryButton(title: "Ask Phone for ADB", action: onEnableADB)
            } else if link.canReconnectLink {
                SetupPrimaryButton(
                    title: link.reconnecting ? "Connecting…" : "Reconnect Phone",
                    isLoading: link.reconnecting,
                    action: onReconnectLink
                )
            }
        }
    }
}
