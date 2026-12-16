import SwiftUI

/// Top forwarded apps with per-app sound pickers and stat reset (Settings → Notification Forwarding).
struct ForwardedAppsList: View {
    @Bindable var model: AppModel

    var body: some View {
        GlassGroup(spacing: 12) {
            VStack(spacing: 0) {
                ForEach(model.topApps) { app in
                    ForwardedAppRow(
                        app: app,
                        sound: model.sound(forPkg: app.pkg),
                        epoch: model.iconCacheEpoch,
                        onSoundChange: { model.setSound($0, forPkg: app.pkg) },
                        onReset: { model.resetTopAppStats(app) }
                    )
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if model.topApps.isEmpty {
                    Text("No apps enabled")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                }
            }
        }
        .animation(.easeInOut(duration: 0.18), value: model.topApps.map(\.hash))
    }
}

/// One forwarded app: icon, label + usage, sound picker, and reset-stats button.
struct ForwardedAppRow: View {
    let app: TopAppInfo
    let sound: NotifSound
    let epoch: Int
    let onSoundChange: (NotifSound) -> Void
    let onReset: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            AppIconBadge(appHash: app.hash, epoch: epoch, size: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(app.label)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                if let sub = topAppSubtitle(app) {
                    Text(sub)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 4)

            Picker("", selection: Binding(get: { sound }, set: onSoundChange)) {
                ForEach(NotifSound.allCases) { s in
                    Text(s.rawValue).tag(s)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 86)

            Button("Reset", action: onReset)
                .controlSize(.small)
                .accessibilityLabel("Reset stats for \(app.label)")
                .help("Reset stats for \(app.label)")
        }
        .padding(.vertical, 6)
    }
}

/// "2 interactions · 4m" usage summary for a forwarded app.
func topAppSubtitle(_ app: TopAppInfo) -> String? {
    let ix = app.interactions > 0 ? "\(app.interactions) interaction\(app.interactions == 1 ? "" : "s")" : nil
    let mins = app.foregroundMinutes > 0 ? "\(app.foregroundMinutes)m" : nil
    switch (ix, mins) {
    case (let i?, let m?): return "\(i) · \(m)"
    case (let i?, nil): return i
    case (nil, let m?): return "\(m) / wk"
    case (nil, nil): return nil
    }
}
