import SwiftUI

struct SettingsWindowView: View {
    @Bindable var model: AppModel
    @Bindable var navigation: SettingsNavigationState
    @State var showAddFolderSync = false

    init(model: AppModel, navigation: SettingsNavigationState) {
        self.model = model
        self.navigation = navigation
    }

    #if DEBUG
    /// Fake call through the real `activeCall` path (pill + Live Activity).
    /// Accept morphs ringing -> ongoing and the red button ends both, locally.
    /// Debug builds only; compiled out of release.
    var callPreviewCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Call UI Preview", icon: "phone.fill")
            SettingCard {
                SettingRow(
                    title: "Incoming call",
                    subtitle: "Ringing pill. Answer turns it into an ongoing call."
                ) {
                    Button("Simulate") { model.notifications.simulateCall(state: "ringing") }
                        .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                        .frame(width: 84)
                        .disabled(model.notifications.isStubCall)
                }

                SettingDivider()

                SettingRow(
                    title: "Ongoing call",
                    subtitle: "Collapsed pill with the red hang-up button"
                ) {
                    Button("Simulate") { model.notifications.simulateCall(state: "active") }
                        .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                        .frame(width: 84)
                        .disabled(model.notifications.isStubCall)
                }

                if model.notifications.isStubCall {
                    SettingDivider()

                    SettingRow(
                        title: "Previewing a call",
                        subtitle: model.notifications.activeCall?.state == "ringing" ? "Ringing now" : "Ongoing now"
                    ) {
                        Button("End preview") { model.notifications.endStubCall() }
                            .buttonStyle(FlowActionButtonStyle(tint: .red))
                            .frame(width: 96)
                    }
                }
            }
        }
    }
    #endif

}
