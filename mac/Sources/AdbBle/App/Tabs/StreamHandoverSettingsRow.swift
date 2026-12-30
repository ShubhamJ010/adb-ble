import SwiftUI

struct StreamHandoverSettingsRow: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingToggle(
                title: "Smart Stream",
                subtitle: "Offer paused local videos to your phone",
                tooltip: "Streams local files from IINA, VLC, mpv, QuickTime, Infuse, and Elmedia over Wi-Fi with HTTP range requests, so your phone seeks without copying the file. Pressing play on Mac clears an untapped offer. The local server shuts down after the idle timeout.",
                isOn: Binding(get: { model.settings.isAutoVideoHandoverEnabled }, set: { model.settings.isAutoVideoHandoverEnabled = $0 })
            )
            SettingDivider()
            SettingToggle(
                title: "Send playback timestamp",
                subtitle: "Start the phone stream at your current Mac position",
                isOn: Binding(get: { model.settings.streamSendResumePos }, set: { model.settings.streamSendResumePos = $0 })
            )
            SettingDivider()
            SettingToggle(
                title: "Cancel offer on resume",
                subtitle: "Dismiss an untapped offer when you press play on Mac",
                isOn: Binding(get: { model.settings.streamCancelOnResume }, set: { model.settings.streamCancelOnResume = $0 })
            )
            SettingDivider()
            SettingRow(
                title: "Close untapped offer",
                subtitle: "Dismiss the offer notification if unopened"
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
                subtitle: "Stop the local server when nothing is fetched"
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
