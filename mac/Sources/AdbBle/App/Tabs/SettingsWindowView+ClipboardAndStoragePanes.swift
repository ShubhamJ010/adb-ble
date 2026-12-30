import AppKit
import SwiftUI

extension SettingsWindowView {
    var clipboardHistoryCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "History", icon: "clock.arrow.circlepath")
            SettingCard {
                SettingRow(
                    title: "Retention",
                    subtitle: "Keep items 1 to 7 days. Pinned items stay."
                ) {
                    Picker(
                        "",
                        selection: Binding(
                            get: { min(7, max(1, model.clipboard.clipRetentionHours / 24)) },
                            set: { model.setClipRetentionHours($0 * 24) }
                        )
                    ) {
                        ForEach(1...7, id: \.self) { day in
                            Text(day == 1 ? "1 day" : "\(day) days").tag(day)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 96)
                    .accessibilityLabel("Clipboard history retention")
                }

                SettingDivider()

                SettingRow(
                    title: "Clear History",
                    subtitle: "Remove all items on this Mac and the phone"
                ) {
                    Button("Clear") { model.clearClipHistory() }
                        .buttonStyle(FlowActionButtonStyle(tint: .red))
                        .frame(width: 64)
                        .disabled(model.clipFeed.isEmpty)
                        .opacity(model.clipFeed.isEmpty ? 0.4 : 1)
                }
            }
        }
    }

    // MARK: - Link & Files

    var connectionsCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Bluetooth & ADB", icon: "antenna.radiowaves.left.and.right")
            SettingCard {
                SettingToggle(
                    title: "Auto-connect Bluetooth",
                    subtitle: "Connect when the phone is discovered",
                    isOn: $model.autoGattConnect
                )

                SettingDivider()

                SettingToggle(
                    title: "Auto-connect ADB",
                    subtitle: "Connect when the phone ADB port is ready",
                    isOn: $model.autoConnect
                )

                SettingDivider()

                SettingToggle(
                    title: "Update Android app",
                    subtitle: "Install this Mac's bundled app over temporary ADB",
                    isOn: $model.autoUpdatePhoneApp
                )

                SettingDivider()

                SettingToggle(
                    title: "Extended BLE range",
                    subtitle: "Higher beacon TX power through walls; uses slightly more battery",
                    isOn: $model.isBleHighTxPowerEnabled
                )
            }
        }
    }

    var incomingSharesCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Incoming Shares", icon: "arrow.down.doc")
            SettingCard {
                SettingToggle(
                    title: "Auto-accept shares",
                    subtitle: "Save without asking",
                    isOn: $model.isAutoAcceptSharesEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Install shared APKs",
                    subtitle: "Offer install after sending",
                    isOn: $model.isInstallSharedApksEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Preview received files",
                    subtitle: "Quick Look after save",
                    isOn: $model.isPreviewReceivedFilesEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Auto-copy shared images",
                    subtitle: "Single image ≤ 12 MB goes to clipboard",
                    isOn: $model.isAutoCopySharedImageEnabled
                )
            }
        }
    }

    var headlessWebDavCategory: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                SettingSectionHeader(title: "Rclone Sync", icon: "arrow.triangle.2.circlepath")
                Spacer(minLength: 0)
                Button {
                    showAddFolderSync = true
                } label: {
                    Label("Add Folder…", systemImage: "plus")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .sheet(isPresented: $showAddFolderSync) {
                    AddFolderSyncSheet(
                        existingIds: showAddFolderSync ? Set(model.folderSyncSession.folderSyncRules.map(\.id)) : []
                    ) { rule in
                        model.updateFolderSyncRule(rule)
                    }
                }
            }

            SettingCard {
                if model.folderSyncSession.folderSyncRules.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.secondary.opacity(0.7))
                        Text("No synced folders")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.92))
                        Text("Click Add Folder… or run adbble sync add <mac-path> <phone-path>")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 18)
                } else {
                    ForEach(Array(model.folderSyncSession.folderSyncRules.enumerated()), id: \.element.id) { index, rule in
                        if index > 0 { SettingDivider() }
                        FolderSyncSettingsRow(
                            rule: rule,
                            isSyncing: model.folderSyncSession.activeFolderSyncId == rule.id,
                            canSync: model.link.isGattConnected && model.folderSyncSession.activeFolderSyncId == nil,
                            onRun: {
                                Task { await model.runFolderSync(id: rule.id, reason: "manual") }
                            },
                            onPreview: {
                                Task { await model.runFolderSync(id: rule.id, dryRun: true, reason: "manual") }
                            },
                            onTogglePause: {
                                _ = model.setFolderSyncPaused(id: rule.id, paused: !rule.paused)
                            },
                            onReveal: {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: rule.macPath)])
                            },
                            onRemove: {
                                _ = model.removeFolderSyncRule(id: rule.id)
                            }
                        )
                    }
                }
            }

            SettingCard {
                SettingToggle(
                    title: "Open menu bar on sync",
                    subtitle: "Show the widgets popup automatically when folder sync starts",
                    isOn: $model.isFolderSyncAutoOpenEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Sync notifications",
                    subtitle: "Notify on start, complete, check, and failure",
                    isOn: $model.isHeadlessSyncNotifyEnabled
                )
                SettingDivider()
                SettingRow(
                    title: "Close idle server",
                    subtitle: "Stop the headless loopback server after inactivity"
                ) {
                    Picker("", selection: $model.headlessIdleMinutes) {
                        ForEach(AppModel.headlessIdleOptions, id: \.self) { min in
                            Text("\(min) min").tag(min)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 92)
                }
                SettingDivider()
                SettingRow(
                    title: "Completion delay",
                    subtitle: "Quiet gap before marking a sync finished"
                ) {
                    Picker("", selection: $model.headlessSettleSeconds) {
                        ForEach(AppModel.headlessSettleOptions, id: \.self) { sec in
                            Text("\(sec) s").tag(sec)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 92)
                }
                if !model.storage.headlessSyncHistory.isEmpty {
                    SettingDivider()
                    SettingRow(
                        title: "Sync history",
                        subtitle: "\(model.storage.headlessSyncHistory.count) recent session(s)"
                    ) {
                        Button("Clear") {
                            model.storage.headlessSyncHistory = []
                            HeadlessSyncRecord.save([])
                        }
                        .buttonStyle(FlowActionButtonStyle(tint: Color(red: 0.86, green: 0.34, blue: 0.32)))
                        .frame(width: 64)
                    }
                }
            }
        }
    }

    var storageCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Storage", icon: "externaldrive")
            SettingCard {
                SettingToggle(
                    title: "Auto-mount Phone Storage",
                    subtitle: "Mount /sdcard in Finder when the phone connects",
                    isOn: $model.isAutoMountStorageEnabled
                )

                SettingDivider()

                SettingToggle(
                    title: "Mac WebDAV Server",
                    subtitle: "Share Mac folders with Android file apps",
                    isOn: $model.macShareEnabled
                )

                if model.macShareEnabled {
                    SettingDivider()

                    SettingRow(
                        title: "Folders",
                        subtitle: macShareFoldersSubtitle
                    ) {
                        Picker("", selection: $model.macShareScopeRaw) {
                            Text("Curated").tag(LocalMacFs.Scope.curated.rawValue)
                            Text("Home").tag(LocalMacFs.Scope.home.rawValue)
                            Text("Custom").tag(LocalMacFs.Scope.custom.rawValue)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 112)
                        .accessibilityLabel("Shared folders")
                    }

                    if model.macShareScopeRaw == LocalMacFs.Scope.custom.rawValue {
                        SettingDivider()

                        SettingRow(
                            title: "Folder",
                            subtitle: model.macShareCustomPath ?? "Not picked yet"
                        ) {
                            Button("Pick") { pickMacShareFolder() }
                                .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                                .frame(width: 64)
                        }
                    }

                    SettingDivider()

                    SettingToggle(
                        title: "Read only",
                        subtitle: "Block uploads, deletes, and renames",
                        isOn: $model.macShareReadOnly
                    )

                    SettingDivider()

                    SettingToggle(
                        title: "Block when Mac is locked",
                        subtitle: "Deny access while the screen is locked",
                        isOn: $model.macShareRequireUnlocked
                    )

                    SettingDivider()

                    MacShareEndpointRow(
                        endpointURL: model.macShare.macSharePublicURL,
                        hostIP: model.macShare.macShareBindIP,
                        errorText: model.macShare.macShareLastError,
                        password: model.macShareToken,
                        isGattConnected: model.link.isGattConnected,
                        onSendToPhone: { model.sendMacShareToPhone() })
                }
            }
        }
    }

    var macShareFoldersSubtitle: String {
        switch model.macShareScopeRaw {
        case LocalMacFs.Scope.home.rawValue:
            return "Home folder. Hidden files stay hidden."
        case LocalMacFs.Scope.custom.rawValue:
            return "One folder you pick."
        default:
            return "Downloads, Desktop, Documents, Pictures"
        }
    }

}
