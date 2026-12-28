import AppKit
import Observation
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
                !model.usesLiveActivities && model.activeCall.map { $0.state != "ended" } == true
            },
            tint: { _ in .green },
            makeView: { model in
                guard !model.usesLiveActivities,
                      let call = model.activeCall, call.state != "ended" else { return nil }
                return AnyView(CallWidgetCard(call: call, model: model))
            }
        ),
        ActivityWidget(
            id: "transfer",
            autoOpen: true,
            isActive: { model in !model.usesLiveActivities && model.transfer != nil },
            tint: { model in
                switch model.transfer?.phase {
                case .succeeded: return .green
                case .failed: return .red
                default: return .accentColor
                }
            },
            makeView: { model in
                guard !model.usesLiveActivities, let transfer = model.transfer else { return nil }
                return AnyView(TransferWidgetCard(transfer: transfer, model: model))
            }
        ),
        ActivityWidget(
            id: "headlessSync",
            autoOpen: true,
            isActive: { model in
                model.folderSyncBatch != nil
                    || (model.isGattConnected
                        && model.isStorageHeadless
                        && (model.storageSyncActive || model.storageSyncDone))
            },
            tint: { model in
                if let batch = model.folderSyncBatch {
                    return Color(nsColor: batch.overallStatus.nsColor)
                }
                return model.storageSyncDone ? .green : .teal
            },
            makeView: { model in
                if let batch = model.folderSyncBatch {
                    return AnyView(
                        FolderSyncBatchCard(
                            batch: batch,
                            onAction: {
                                if batch.isRunning {
                                    model.cancelFolderSyncBatch()
                                } else {
                                    model.dismissFolderSyncBatch()
                                }
                            }
                        )
                        .widgetCardSurface(cornerRadius: 16)
                    )
                }
                guard model.isGattConnected,
                      model.isStorageHeadless && (model.storageSyncActive || model.storageSyncDone) else {
                    return nil
                }
                return AnyView(
                    HeadlessSyncCard(
                        bytes: model.storageSyncBytes,
                        folder: model.storageSyncFolder.map { model.storageSyncMulti ? "\($0)…" : $0 },
                        download: model.storageSyncDownload,
                        rate: model.storageSyncRate,
                        isDone: model.storageSyncDone,
                        url: model.storageServer?.loopbackURL,
                        isBusy: model.isStorageBusy,
                        onStop: { model.unmountStorage() }
                    )
                    .widgetCardSurface(cornerRadius: 16)
                )
            }
        ),
        ActivityWidget(
            id: "media",
            isActive: { model in model.isGattConnected && model.mediaState != nil },
            tint: { model in
                guard let artHash = model.mediaState?.artHash,
                      let art = IconCache.shared.cachedAlbumArtImage(for: artHash),
                      let color = art.dominantBleedColor else {
                    return .accentColor
                }
                return color
            },
            makeView: { model in
                guard model.isGattConnected, let media = model.mediaState else { return nil }
                return AnyView(MediaWidgetView(media: media, model: model))
            }
        ),
        ActivityWidget(
            id: "noticeCaffeinate",
            isActive: { model in model.caffeinateExpiresAt != nil },
            tint: { _ in .orange },
            makeView: { model in
                guard let expiresAt = model.caffeinateExpiresAt else { return nil }
                return AnyView(
                    CaffeinateNoticeCard(expiresAt: expiresAt) {
                        model.stopCaffeinate(reason: "user stop")
                    }
                )
            }
        ),
        ActivityWidget(
            id: "noticePhoneUpdate",
            isActive: { model in
                if case .idle = model.phoneUpdateState { return false }
                return true
            },
            tint: { model in
                switch model.phoneUpdateState {
                case .updated: return .green
                case .failed: return .orange
                default: return .blue
                }
            },
            makeView: { model in
                switch model.phoneUpdateState {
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
                            action: ("Done", { model.phoneUpdateState = .idle }),
                            autoDismissAfter: 5,
                            onDismiss: { model.phoneUpdateState = .idle }
                        )
                    )
                case .failed(let message):
                    return AnyView(
                        NoticeCard(
                            title: "Update failed",
                            detail: message,
                            symbol: "exclamationmark.circle.fill",
                            tint: .orange,
                            action: ("Retry", { Task { await model.updatePhoneApp() } }),
                            autoDismissAfter: 8,
                            onDismiss: { model.phoneUpdateState = .idle }
                        )
                    )
                }
            }
        ),
        ActivityWidget(
            id: "noticeError",
            isActive: { model in model.errorPresentation != nil },
            tint: { _ in .orange },
            makeView: { model in
                guard let presentation = model.errorPresentation else { return nil }
                return AnyView(
                    NoticeCard(
                        title: presentation.title,
                        detail: presentation.detail,
                        symbol: "exclamationmark.triangle.fill",
                        tint: .orange,
                        autoDismissAfter: 8,
                        onDismiss: { model.errorText = nil }
                    )
                )
            }
        )
    ]
}
