import SwiftUI

struct ActivityWidget: Identifiable {
    let id: String
    /// When true, transitioning from inactive to active auto-opens `.widgets`.
    let autoOpen: Bool
    /// Cheap presence check so observation never allocates SwiftUI view trees.
    let isActive: (AppModel) -> Bool
    let tint: (AppModel) -> Color
    let makeView: (AppModel) -> AnyView?

    init(
        id: String,
        autoOpen: Bool = false,
        isActive: @escaping (AppModel) -> Bool,
        tint: @escaping (AppModel) -> Color,
        makeView: @escaping (AppModel) -> AnyView?
    ) {
        self.id = id
        self.autoOpen = autoOpen
        self.isActive = isActive
        self.tint = tint
        self.makeView = makeView
    }

    static func activeIDs(in model: AppModel) -> [String] {
        all.compactMap { $0.isActive(model) ? $0.id : nil }
    }

    static let autoOpenIDs: Set<String> = Set(all.filter(\.autoOpen).map(\.id))

    static let all: [ActivityWidget] = [
        ActivityWidget(
            id: "call",
            autoOpen: true,
            isActive: { model in
                !model.settings.usesLiveActivities && model.notifications.activeCall.map { $0.state != "ended" } == true
            },
            tint: { _ in .green },
            makeView: { model in
                guard !model.settings.usesLiveActivities,
                      let call = model.notifications.activeCall, call.state != "ended" else { return nil }
                return AnyView(CallWidgetCard(call: call, model: model))
            }
        ),
        ActivityWidget(
            id: "transfer",
            autoOpen: true,
            isActive: { model in !model.settings.usesLiveActivities && model.transferStore.transfer != nil },
            tint: { model in
                switch model.transferStore.transfer?.phase {
                case .succeeded: return .green
                case .failed: return .red
                default: return .accentColor
                }
            },
            makeView: { model in
                guard !model.settings.usesLiveActivities, let transfer = model.transferStore.transfer else { return nil }
                return AnyView(TransferWidgetCard(transfer: transfer, model: model))
            }
        ),
        ActivityWidget(
            id: "headlessSync",
            autoOpen: true,
            isActive: { model in
                model.folderSyncSession.folderSyncBatch != nil
                    || (model.link.isGattConnected
                        && model.storage.isStorageHeadless
                        && (model.storage.storageSyncActive || model.storage.storageSyncDone))
            },
            tint: { model in
                if let batch = model.folderSyncSession.folderSyncBatch {
                    return Color(nsColor: batch.overallStatus.nsColor)
                }
                return model.storage.storageSyncDone ? .green : .teal
            },
            makeView: { model in
                if let batch = model.folderSyncSession.folderSyncBatch {
                    return AnyView(
                        FolderSyncBatchCard(
                            batch: batch,
                            onAction: {
                                if batch.isRunning {
                                    model.folderSyncSession.cancelFolderSyncBatch()
                                } else {
                                    model.folderSyncSession.dismissFolderSyncBatch()
                                }
                            }
                        )
                        .widgetCardSurface(cornerRadius: 16)
                    )
                }
                guard model.link.isGattConnected,
                      model.storage.isStorageHeadless && (model.storage.storageSyncActive || model.storage.storageSyncDone) else {
                    return nil
                }
                return AnyView(
                    HeadlessSyncCard(
                        bytes: model.storage.storageSyncBytes,
                        folder: model.storage.storageSyncFolder.map { model.storage.storageSyncMulti ? "\($0)…" : $0 },
                        download: model.storage.storageSyncDownload,
                        rate: model.storage.storageSyncRate,
                        isDone: model.storage.storageSyncDone,
                        url: model.storage.storageServer?.loopbackURL,
                        isBusy: model.storage.isStorageBusy,
                        onStop: { model.storage.unmountStorage() }
                    )
                    .widgetCardSurface(cornerRadius: 16)
                )
            }
        ),
        ActivityWidget(
            id: "media",
            isActive: { model in model.link.isGattConnected && model.media.mediaState != nil },
            tint: { model in
                guard let artHash = model.media.mediaState?.artHash,
                      let art = IconCache.shared.cachedAlbumArtImage(for: artHash),
                      let color = art.dominantBleedColor else {
                    return .accentColor
                }
                return color
            },
            makeView: { model in
                guard model.link.isGattConnected, let media = model.media.mediaState else { return nil }
                return AnyView(MediaWidgetView(media: media, model: model))
            }
        ),
        ActivityWidget(
            id: "noticeCaffeinate",
            isActive: { model in model.caffeinate.isActive },
            tint: { _ in .orange },
            makeView: { model in
                guard let expiresAt = model.caffeinate.expiresAt else { return nil }
                return AnyView(
                    CaffeinateNoticeCard(expiresAt: expiresAt) {
                        model.caffeinate.stop(reason: "user stop")
                    }
                )
            }
        ),
        ActivityWidget(
            id: "noticePhoneUpdate",
            isActive: { model in
                if case .idle = model.onDemand.phoneUpdateState { return false }
                return true
            },
            tint: { model in
                switch model.onDemand.phoneUpdateState {
                case .updated: return .green
                case .failed: return .orange
                default: return .blue
                }
            },
            makeView: { model in
                switch model.onDemand.phoneUpdateState {
                case .idle:
                    return nil
                case .updating(let phase):
                    return AnyView(
                        NoticeCard(
                            title: "Updating Android app",
                            detail: phase,
                            symbol: nil,
                            tint: .blue,
                            showsSpinner: true
                        )
                    )
                case .updated:
                    return AnyView(
                        NoticeCard(
                            title: "Android app updated",
                            detail: "Version \(SetupConfig.bundledAppVersionName) is now running",
                            symbol: "checkmark.circle.fill",
                            tint: .green,
                            action: ("Done", { model.onDemand.phoneUpdateState = .idle }),
                            autoDismissAfter: 5,
                            onDismiss: { model.onDemand.phoneUpdateState = .idle }
                        )
                    )
                case .failed(let message):
                    return AnyView(
                        NoticeCard(
                            title: "Update failed",
                            detail: message,
                            symbol: "exclamationmark.circle.fill",
                            tint: .orange,
                            action: ("Retry", { Task { await model.onDemand.updatePhoneApp() } }),
                            autoDismissAfter: 8,
                            onDismiss: { model.onDemand.phoneUpdateState = .idle }
                        )
                    )
                }
            }
        ),
        ActivityWidget(
            id: "noticeError",
            isActive: { model in model.device.errorPresentation != nil },
            tint: { _ in .orange },
            makeView: { model in
                guard let presentation = model.device.errorPresentation else { return nil }
                return AnyView(
                    NoticeCard(
                        title: presentation.title,
                        detail: presentation.detail,
                        symbol: "exclamationmark.triangle.fill",
                        tint: .orange,
                        autoDismissAfter: 8,
                        onDismiss: { model.device.errorText = nil }
                    )
                )
            }
        )
    ]
}
