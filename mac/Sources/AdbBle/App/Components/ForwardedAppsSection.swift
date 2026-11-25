import SwiftUI

/// Enabled forwarded apps with per-app sound pickers (Settings → Notification Forwarding).
/// Disabled apps leave this list and collapse into `HiddenAppsSection` below it.
struct ForwardedAppsList: View {
    @Bindable var model: AppModel

    var body: some View {
        let enabledApps = model.topApps.filter(\.enabled)

        VStack(spacing: 0) {
            ForEach(enabledApps) { app in
                ForwardedAppRow(
                    app: app,
                    sound: model.sound(forPkg: app.pkg),
                    epoch: model.iconCacheEpoch,
                    onSoundChange: { model.setSound($0, forPkg: app.pkg) },
                    onToggle: { model.toggleTopApp(app) }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if enabledApps.isEmpty {
                Text("No apps enabled")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: enabledApps.map(\.hash))
    }
}

/// One forwarded app: icon, label + usage, sound picker, on/off switch.
struct ForwardedAppRow: View {
    let app: TopAppInfo
    let sound: NotifSound
    let epoch: Int
    let onSoundChange: (NotifSound) -> Void
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            AppIconBadge(appHash: app.hash, epoch: epoch, size: 18)

            VStack(alignment: .leading, spacing: 0) {
                Text(app.label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                if let sub = topAppSubtitle(app) {
                    Text(sub)
                        .font(.system(size: 9.5))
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
            .controlSize(.mini)
            .frame(width: 78)

            Toggle("", isOn: Binding(get: { true }, set: { _ in onToggle() }))
                .labelsHidden()
                .controlSize(.mini)
        }
        .padding(.vertical, 2)
    }
}

/// Compact, collapsed-by-default tray for apps that were toggled off,
/// so they stay reachable and can be switched back on.
struct HiddenAppsSection: View {
    let apps: [TopAppInfo]
    let epoch: Int
    let onToggle: (TopAppInfo) -> Void

    @State private var isExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text("Hidden Apps")
                        .font(.system(size: 10, weight: .semibold))
                    Text("\(apps.count)")
                        .font(.system(size: 9, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.16)))
                    Spacer(minLength: 4)
                    if !isExpanded {
                        Text(apps.map(\.label).joined(separator: ", "))
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
                .padding(.vertical, 3)
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Hide disabled apps" : "Show disabled apps")

            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(apps) { app in
                        HStack(spacing: 6) {
                            AppIconBadge(appHash: app.hash, epoch: epoch, size: 14)
                            Text(app.label)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Toggle("", isOn: Binding(get: { false }, set: { _ in onToggle(app) }))
                                .labelsHidden()
                                .controlSize(.mini)
                        }
                        .padding(.vertical, 1)
                    }
                }
                .padding(.leading, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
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
