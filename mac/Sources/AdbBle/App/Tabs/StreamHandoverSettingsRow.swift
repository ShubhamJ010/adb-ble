import SwiftUI

struct StreamHandoverSettingsRow: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingToggle(
                title: "Smart Stream",
                subtitle: "Offer local video files to your phone when paused",
                tooltip: "Works with IINA, VLC, mpv, QuickTime, Infuse, and Elmedia. Hit play on Mac to clear an untapped offer. Browser videos use copied-link notifications instead.",
                isOn: Binding(get: { model.settings.isAutoVideoHandoverEnabled }, set: { model.settings.isAutoVideoHandoverEnabled = $0 })
            )
            SettingDivider()
            SettingToggle(
                title: "Send playback timestamp",
                subtitle: "Include your current position in local streams and copied browser links",
                isOn: Binding(get: { model.settings.streamSendResumePos }, set: { model.settings.streamSendResumePos = $0 })
            )
            SettingDivider()
            SettingToggle(
                title: "Cancel offer on resume",
                subtitle: "Clear an untapped phone offer when you hit play on Mac again",
                isOn: Binding(get: { model.settings.streamCancelOnResume }, set: { model.settings.streamCancelOnResume = $0 })
            )
            SettingDivider()
            SettingRow(
                title: "Close untapped offer",
                subtitle: "Remove the phone notification if you don’t open it"
            ) {
                Picker("", selection: Binding(get: { model.settings.streamOfferTTLMinutes }, set: { model.settings.streamOfferTTLMinutes = $0 })) {
                    ForEach(AppModel.streamOfferTTLOptions, id: \.self) { min in
                        Text("\(min) min").tag(min)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 92)
            }
            SettingDivider()
            SettingRow(
                title: "Close idle stream",
                subtitle: "Stop the Mac stream server after no video data is fetched"
            ) {
                Picker("", selection: Binding(get: { model.settings.streamIdleMinutes }, set: { model.settings.streamIdleMinutes = $0 })) {
                    ForEach(AppModel.streamIdleOptions, id: \.self) { min in
                        Text("\(min) min").tag(min)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 92)
            }
        }
    }
}
