import SwiftUI

/// Top forwarded apps with per-app sound pickers and stat reset (Settings → Notification Forwarding).
struct ForwardedAppsList: View {
    @Bindable var model: AppModel

    var body: some View {
        GlassGroup(spacing: 12) {
            VStack(spacing: 0) {
                ForEach(model.appList.topApps) { app in
                    ForwardedAppRow(
                        app: app,
                        sound: model.notifications.sound(forPkg: app.pkg),
                        epoch: model.appList.iconCacheEpoch,
                        onSoundChange: { model.notifications.setSound($0, forPkg: app.pkg) },
                        onTogglePin: { model.appList.pinAppNotifications(pkg: app.pkg, allow: !app.pinned) },
                        onReset: { model.appList.resetTopAppStats(app) }
                    )
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if model.appList.topApps.isEmpty {
                    Text("No apps enabled")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                }
            }
        }
        .animation(.easeInOut(duration: 0.18), value: model.appList.topApps.map(\.hash))
    }
}

/// One forwarded app: icon, label + usage, sound picker, and reset-stats button.
struct ForwardedAppRow: View {
    let app: TopAppInfo
    let sound: NotifSound
    let epoch: Int
    let onSoundChange: (NotifSound) -> Void
    let onTogglePin: () -> Void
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

            Button(action: onTogglePin) {
                Image(systemName: app.pinned ? "pin.fill" : "pin")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(app.pinned ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(app.pinned ? "Unpin \(app.label)" : "Pin \(app.label)")
            .accessibilityLabel(app.pinned ? "Unpin \(app.label)" : "Pin \(app.label)")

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

/// "Pinned · 2 interactions · 4m" usage summary for a forwarded app.
func topAppSubtitle(_ app: TopAppInfo) -> String? {
    let ix = app.interactions > 0 ? "\(app.interactions) interaction\(app.interactions == 1 ? "" : "s")" : nil
    let mins = app.foregroundMinutes > 0 ? "\(app.foregroundMinutes)m" : nil
    let usage: String?
    switch (ix, mins) {
    case (let i?, let m?): usage = "\(i) · \(m)"
    case (let i?, nil): usage = i
    case (nil, let m?): usage = "\(m) / wk"
    case (nil, nil): usage = nil
    }
    if app.pinned {
        return usage.map { "Pinned · \($0)" } ?? "Pinned"
    }
    return usage
}
