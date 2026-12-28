import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SetupPreferencesStep: View {
    @Bindable var setup: SetupCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SetupCard {
                SetupRow(
                    title: "Link this Mac",
                    subtitle: "The phone accepts control only from this Mac",
                    tooltip: "Setup writes a per-install token to the phone over ADB. The Mac proves it holds the token before sending control commands over Bluetooth."
                ) {
                    resultBadge(setup.pairResult)
                }

                ForEach(PhoneOption.allCases) { option in
                    SetupCardDivider()
                    SetupRow(
                        title: option.title,
                        subtitle: option.detail,
                        tooltip: option.detail
                    ) {
                        HStack(spacing: 6) {
                            resultBadge(setup.preferenceResults[option] ?? .idle)
                            Toggle("", isOn: binding(for: option))
                                .labelsHidden()
                                .controlSize(.small)
                                .disabled(setup.isApplying)
                                .accessibilityLabel(option.title)
                        }
                    }
                }
            }
            .toggleStyle(.switch)

            if setup.skippingInstall {
                SetupNote(
                    text: "Using the app already on the phone. Update or re-set up later if pairing or settings do not stick.",
                    symbol: "shippingbox",
                    tint: .orange
                )
            }

            if setup.attachedDevice == nil {
                SetupNote(
                    text: "The phone disconnected. Reconnect it over ADB before applying.",
                    symbol: "cable.connector.slash",
                    tint: .orange
                )
            }

            if setup.activity != .idle {
                SetupActivityLine(activity: setup.activity)
            }
        }
    }

    func binding(for option: PhoneOption) -> Binding<Bool> {
        Binding(
            get: { setup.preferences.isEnabled(option) },
            set: { setup.preferences.set(option, $0) }
        )
    }

    @ViewBuilder
    func resultBadge(_ activity: SetupCoordinator.Activity) -> some View {
        switch activity {
        case .idle:
            EmptyView()
        case .working:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 11, height: 11)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
                .symbolReplaceTransition()
                .accessibilityLabel("Applied")
        case .failure:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
                .symbolReplaceTransition()
                .accessibilityLabel("Failed")
        }
    }
}
