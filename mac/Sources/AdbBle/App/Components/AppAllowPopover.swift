import SwiftUI

struct PinPhoneAppRow: View {
    @Bindable var model: AppModel
    @State private var isPresented = false

    private var pinnedCount: Int {
        model.appList.topApps.filter(\.pinned).count
    }

    private var subtitle: String {
        if !model.appList.isTopAppsNotifEnabled {
            return pinnedCount > 0
                ? "\(pinnedCount) pinned · Forwarding only pinned apps."
                : "Forwarding only pinned apps."
        }
        return pinnedCount > 0
            ? "\(pinnedCount) pinned · Pinned apps count in the top \(model.appList.topAppLimit)."
            : "Keep any phone app inside the top \(model.appList.topAppLimit)."
    }

    var body: some View {
        SettingRow(
            title: "Allow app notifications",
            subtitle: subtitle
        ) {
            Button {
                isPresented.toggle()
            } label: {
                Label("Add app", systemImage: "plus")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
            .disabled(!model.link.isGattConnected || model.appList.phoneInstalledApps.isEmpty)
            .popover(isPresented: $isPresented, arrowEdge: .trailing) {
                AllowAppPopover(
                    model: model,
                    activeLabel: "Pinned",
                    inactiveLabel: "Allow",
                    pinnedPackagesSource: { Set(model.appList.topApps.filter(\.pinned).map(\.pkg)) },
                    autoIncludedPackagesSource: { Set(model.appList.topApps.filter { $0.enabled && !$0.pinned }.map(\.pkg)) },
                    usageCounts: [:],
                    onTogglePin: { pkg, allow in model.appList.pinAppNotifications(pkg: pkg, allow: allow) }
                )
            }
        }
    }
}

struct MirrorPinPhoneAppRow: View {
    @Bindable var model: AppModel
    @State private var isPresented = false

    private var pinnedCount: Int {
        model.appList.pinnedMirrorPackages.count
    }

    var body: some View {
        SettingRow(
            title: "Pin mirrored app",
            subtitle: pinnedCount > 0
                ? "\(pinnedCount) pinned · Pinned apps count in the top \(model.appList.mirrorTopAppLimit)."
                : "Keep any phone app pinned inside top mirrored."
        ) {
            Button {
                isPresented.toggle()
            } label: {
                Label("Add app", systemImage: "plus")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
            .disabled(!model.link.isGattConnected || model.appList.phoneInstalledApps.isEmpty)
            .popover(isPresented: $isPresented, arrowEdge: .trailing) {
                AllowAppPopover(
                    model: model,
                    activeLabel: "Pinned",
                    inactiveLabel: "Pin",
                    pinnedPackagesSource: { model.appList.pinnedMirrorPackages },
                    usageCounts: model.appList.mirrorLaunchCounts,
                    onTogglePin: { pkg, allow in
                        if model.appList.pinnedMirrorPackages.contains(pkg) != allow {
                            model.appList.togglePinMirrorApp(pkg)
                        }
                    }
                )
            }
        }
    }
}

struct MirroredAppSettingsRow: View {
    let app: AppListStore.MirroredAppEntry
    let epoch: Int
    let onTogglePin: () -> Void
    let onReset: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            AppIconBadge(appHash: CborCodec.appHash16(app.package), epoch: epoch, size: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(app.label)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button {
                onTogglePin()
            } label: {
                Image(systemName: app.isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(app.isPinned ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(app.isPinned ? "Unpin \(app.label)" : "Pin \(app.label)")
            .accessibilityLabel(app.isPinned ? "Unpin \(app.label)" : "Pin \(app.label)")

            Button("Reset", action: onReset)
                .controlSize(.small)
                .accessibilityLabel("Reset mirror stats for \(app.label)")
                .help("Reset mirror stats for \(app.label)")
        }
        .padding(.vertical, 6)
    }

    private var subtitle: String {
        let opens = app.count == 1 ? "1 open" : "\(app.count) opens"
        if app.isPinned {
            return app.count >= 1 ? "Pinned · \(opens)" : "Pinned"
        }
        return opens
    }
}

private struct AllowAppPopover: View {
    @Bindable var model: AppModel
    let activeLabel: String
    let inactiveLabel: String
    let pinnedPackagesSource: () -> Set<String>
    var autoIncludedPackagesSource: () -> Set<String> = { [] }
    let usageCounts: [String: Int]
    let onTogglePin: (String, Bool) -> Void
    @State private var query = ""
    @State private var pendingState: [String: Bool] = [:]
    @FocusState private var isSearchFocused: Bool

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var pinnedPackages: Set<String> {
        var set = pinnedPackagesSource()
        for (pkg, allow) in pendingState {
            if allow { set.insert(pkg) } else { set.remove(pkg) }
        }
        return set
    }

    private var displayedApps: [PhoneInstalledApp] {
        let pinned = pinnedPackages
        let autoIncluded = autoIncludedPackagesSource()
        let q = trimmedQuery
        let filtered = q.isEmpty
            ? model.appList.phoneInstalledApps
            : model.appList.phoneInstalledApps.filter {
                $0.label.lowercased().contains(q) || $0.pkg.lowercased().contains(q)
            }

        var usedMins: [String: Int] = [:]
        for app in model.appList.phoneTopUsedApps {
            usedMins[app.package] = max(usedMins[app.package] ?? 0, app.foregroundMinutes)
        }
        var topScore: [String: Int] = [:]
        for app in model.appList.topApps {
            topScore[app.pkg] = max(topScore[app.pkg] ?? 0, app.score)
            usedMins[app.pkg] = max(usedMins[app.pkg] ?? 0, app.foregroundMinutes)
        }

        let sorted = filtered.sorted { a, b in
            let pa = pinned.contains(a.pkg)
            let pb = pinned.contains(b.pkg)
            if pa != pb { return pa }

            let aa = autoIncluded.contains(a.pkg)
            let ab = autoIncluded.contains(b.pkg)
            if aa != ab { return aa }

            let ca = usageCounts[a.pkg] ?? 0
            let cb = usageCounts[b.pkg] ?? 0
            if ca != cb { return ca > cb }

            let ma = usedMins[a.pkg] ?? 0
            let mb = usedMins[b.pkg] ?? 0
            if ma != mb { return ma > mb }

            let sa = topScore[a.pkg] ?? 0
            let sb = topScore[b.pkg] ?? 0
            if sa != sb { return sa > sb }

            return a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
        }
        return Array(sorted.prefix(q.isEmpty ? 20 : 24))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Search \(model.appList.phoneInstalledApps.count) phone apps…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($isSearchFocused)
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .liquidGlass(tint: .primary, tintOpacity: 0.04, interactive: true, clear: true, in: Capsule())
            .padding(10)

            Divider().opacity(0.5)

            if displayedApps.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "app.dashed")
                        .font(.system(size: 22))
                        .foregroundStyle(.tertiary)
                    Text("No matching apps")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.vertical, 32)
            } else {
                ScrollView {
                    GlassGroup(spacing: 6) {
                        let autoIncluded = autoIncludedPackagesSource()
                        LazyVStack(spacing: 2) {
                            ForEach(displayedApps) { app in
                                AllowAppRow(
                                    app: app,
                                    isPinned: pinnedPackages.contains(app.pkg),
                                    isAutoIncluded: autoIncluded.contains(app.pkg),
                                    activeLabel: activeLabel,
                                    inactiveLabel: inactiveLabel,
                                    iconEpoch: model.appList.iconCacheEpoch,
                                    onAppearMissingIcon: {
                                        Task { _ = await model.appList.loadMirrorAppIcon(package: app.pkg) }
                                    },
                                    onToggle: {
                                        let next = !pinnedPackages.contains(app.pkg)
                                        withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                                            pendingState[app.pkg] = next
                                        }
                                        onTogglePin(app.pkg, next)
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .frame(width: 316)
        .onAppear { isSearchFocused = true }
        .onChange(of: model.appList.topApps.map { "\($0.pkg):\($0.pinned)" }) { _, _ in
            pendingState.removeAll()
        }
        .onChange(of: model.appList.pinnedMirrorPackages) { _, _ in
            pendingState.removeAll()
        }
    }
}

private struct AllowAppRow: View {
    let app: PhoneInstalledApp
    let isPinned: Bool
    var isAutoIncluded: Bool = false
    let activeLabel: String
    let inactiveLabel: String
    let iconEpoch: Int
    let onAppearMissingIcon: () -> Void
    let onToggle: () -> Void

    @State private var isHovered = false

    private var appHash: UInt16 {
        CborCodec.appHash16(app.pkg)
    }

    var body: some View {
        HStack(spacing: 10) {
            AppIconBadge(appHash: appHash, epoch: iconEpoch, size: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(app.label)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Text(app.pkg)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button(action: onToggle) {
                let chipSymbol = isPinned ? "pin.fill" : (isAutoIncluded ? "checkmark" : "plus")
                let chipLabel = isPinned ? activeLabel : (isAutoIncluded ? "Allowed" : inactiveLabel)
                let isHighlighted = isPinned || isAutoIncluded
                HStack(spacing: 4) {
                    Image(systemName: chipSymbol)
                        .font(.system(size: 10, weight: .semibold))
                    Text(chipLabel)
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(isHighlighted ? Color.accentColor : Color.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .liquidGlass(
                    tint: isHighlighted ? .accentColor : .primary,
                    tintOpacity: isPinned ? 0.22 : (isAutoIncluded ? 0.14 : (isHovered ? 0.12 : 0.06)),
                    interactive: true,
                    clear: true,
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help(isPinned ? "Unpin \(app.label)" : (isAutoIncluded ? "Already forwarded · Click to pin \(app.label)" : "\(inactiveLabel) \(app.label)"))
            .accessibilityLabel(isPinned ? "Unpin \(app.label)" : (isAutoIncluded ? "Pin \(app.label)" : "\(inactiveLabel) \(app.label)"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.06) : .clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onHover { hovering in isHovered = hovering }
        .onAppear {
            if IconCache.shared.cachedAppIconImage(for: appHash) == nil {
                onAppearMissingIcon()
            }
        }
    }
}
