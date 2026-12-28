import AppKit
import Observation
import SwiftUI

struct StreamHandoverSettingsRow: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingToggle(
                title: "Smart Stream",
                subtitle: "Offer local video files to your phone when paused",
                tooltip: "Works with IINA, VLC, mpv, QuickTime, Infuse, and Elmedia. Hit play on Mac to clear an untapped offer. Browser videos use copied-link notifications instead.",
                isOn: $model.isAutoVideoHandoverEnabled
            )
            SettingDivider()
            SettingToggle(
                title: "Send playback timestamp",
                subtitle: "Include your current position in local streams and copied browser links",
                isOn: $model.streamSendResumePos
            )
            SettingDivider()
            SettingToggle(
                title: "Cancel offer on resume",
                subtitle: "Clear an untapped phone offer when you hit play on Mac again",
                isOn: $model.streamCancelOnResume
            )
            SettingDivider()
            SettingRow(
                title: "Close untapped offer",
                subtitle: "Remove the phone notification if you don’t open it"
            ) {
                Picker("", selection: $model.streamOfferTTLMinutes) {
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
                Picker("", selection: $model.streamIdleMinutes) {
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
