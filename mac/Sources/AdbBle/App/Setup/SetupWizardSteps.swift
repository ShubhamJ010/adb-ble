import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Welcome

struct SetupConnectStep: View {
    @Bindable var setup: SetupCoordinator
    let link: SetupLinkStatus
    let error: AppModel.ErrorPresentation?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if setup.intent.usesBluetoothInConnect {
                SetupLinkCard(link: link)
            }

            if !setup.isAdbAvailable {
                SetupNote(
                    text: "adb not found. Install Android platform-tools or set $ADB.",
                    symbol: "exclamationmark.triangle.fill",
                    tint: .orange
                )
            }

            if setup.readyDevices.isEmpty {
                if setup.intent.usesBluetoothInConnect {
                    VStack(alignment: .leading, spacing: 8) {
                        SetupInstructionRow(index: 1, text: "Keep the phone near this Mac. Open the ADB BLE app on it.")
                        SetupInstructionRow(index: 2, text: "Keep both devices on the same Wi-Fi for wireless ADB.")
                    }
                    waitingCard(hint: link.waitingHint)
                } else {
                    newPhoneConnectContent
                }
            } else {
                deviceListSection
            }

            if let blocked = setup.blockedDevice {
                SetupNote(
                    text: blocked.needsApproval
                        ? "Approve the debugging prompt on \(blocked.displayName), then check again."
                        : "\(blocked.displayName) is attached but offline. Reconnect debugging and retry.",
                    symbol: "exclamationmark.triangle.fill",
                    tint: .orange
                )
            }

            if setup.intent.usesBluetoothInConnect, setup.attachedDevice == nil, let error {
                SetupNote(text: error.detail, symbol: "exclamationmark.triangle.fill", tint: .orange)
            }

            if setup.attachedIsRegistered && !setup.allowsRegisteredDevice {
                SetupNote(
                    text: "This phone is already set up. Connect another phone above, or reconfigure it.",
                    symbol: "checkmark.circle.fill",
                    tint: .green
                )
            }
        }
    }

    @ViewBuilder
    var deviceListSection: some View {
        let ready = setup.readyDevices
        let selectable = ready.count > 1

        VStack(alignment: .leading, spacing: 10) {
            if selectable {
                Text("Select a phone (\(ready.count) connected)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            ForEach(ready) { device in
                SetupDeviceRow(
                    device: device,
                    isRegistered: setup.isRegistered(device),
                    isSelected: setup.attachedDevice?.serial == device.serial,
                    isSelectable: selectable,
                    onSelect: { setup.selectDevice(device) }
                )
            }

            if !setup.intent.usesBluetoothInConnect {
                SetupInlineButton(
                    title: setup.showAddNewConnection ? "Hide Connection Options" : "Connect Another Phone",
                    systemImage: setup.showAddNewConnection ? "minus" : "plus"
                ) {
                    setup.showAddNewConnection.toggle()
                }

                if setup.showAddNewConnection {
                    newPhoneConnectContent
                        .padding(.top, 2)
                }
            }
        }
    }

    @ViewBuilder
    var newPhoneConnectContent: some View {
        Picker("Connection method", selection: $setup.connectMethod) {
            ForEach(SetupConnectMethod.allCases) { method in
                Text(method.rawValue).tag(method)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()

        if setup.connectMethod == .usb {
            VStack(alignment: .leading, spacing: 8) {
                SetupInstructionRow(index: 1, text: "Plug the phone into this Mac with a USB cable.")
                SetupInstructionRow(index: 2, text: "Turn on USB debugging in Developer options.")
                SetupInstructionRow(index: 3, text: "Approve the debugging prompt on the phone.")
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                SetupInstructionRow(index: 1, text: "Turn on Wireless debugging on the same Wi-Fi.")
                SetupInstructionRow(index: 2, text: "First time on this Mac? Pair with the 6-digit code, then connect.")
            }
            wirelessCard
            SetupActivityLine(activity: setup.activity)
        }

        if setup.readyDevices.isEmpty && setup.isAdbAvailable {
            waitingCard(hint: "Scanning for a phone over ADB…")
        }
    }

    var wirelessCard: some View {
        SetupCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Pair (first time)")
                    .font(.subheadline.weight(.semibold))
                HStack(spacing: 6) {
                    TextField("IP:port", text: $setup.wirelessPairAddress)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .accessibilityLabel("Pairing address")
                    TextField("Code", text: $setup.wirelessPairCode)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .frame(width: 72)
                        .accessibilityLabel("Pairing code")
                    SetupInlineButton(
                        title: "Pair",
                        isLoading: setup.activity.isWorking
                    ) {
                        Task { await setup.pairWireless() }
                    }
                }
            }
            .padding(.vertical, 8)

            SetupCardDivider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Connect")
                    .font(.subheadline.weight(.semibold))
                HStack(spacing: 6) {
                    TextField("IP:port", text: $setup.wirelessConnectAddress)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .accessibilityLabel("Wireless debugging address")
                        .onSubmit {
                            Task { await setup.connectWireless() }
                        }
                    SetupInlineButton(
                        title: "Connect",
                        isLoading: setup.activity.isWorking
                    ) {
                        Task { await setup.connectWireless() }
                    }
                }
            }
            .padding(.vertical, 8)
        }
    }

    func waitingCard(hint: String) -> some View {
        HStack(alignment: .center, spacing: 11) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text("Waiting for a phone")
                    .font(.callout.weight(.medium))
                Text(hint)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}
