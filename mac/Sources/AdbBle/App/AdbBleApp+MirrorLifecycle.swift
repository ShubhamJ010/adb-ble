import AppKit
import SwiftUI

@MainActor
extension AppDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            // Finder double-click on an .apk: install it on the phone.
            if url.isFileURL {
                if url.pathExtension.lowercased() == "apk" {
                    model.transferStore.installAPK(url)
                }
                continue
            }
            switch url.host {
            case "pull":
                model.clipboard.pullClipboard()
            case "push":
                model.clipboard.pushClipboard()
            case "refresh":
                model.clipboard.refreshClipboard()
            case "mount":
                model.storage.toggleStorageMount()
            case "share":
                model.transferStore.ingestShareURL(url)
            case "download-shares":
                model.transferStore.downloadAllShares()
            case "call":
                // Live Activity card buttons (adbble:// links; see
                // LiveActivityURL for why these are not App Intents).
                if let action = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "action" })?.value {
                    model.notifications.respondToCall(action)
                }
            case "transfer":
                if let action = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "action" })?.value {
                    switch action {
                    case "cancel": model.transferStore.cancelTransfer()
                    case "accept": model.transferStore.acceptPendingShares()
                    case "reject": model.transferStore.rejectPendingShares()
                    case "retry": model.transferStore.retryTransfer()
                    case "install": model.transferStore.installSharedAPK()
                    case "finder": model.transferStore.revealTransferInFinder()
                    case "dismiss": model.transferStore.dismissTransfer()
                    default: break
                    }
                }
            default:
                break
            }
        }
    }

    /// Opens the floating mirror window. ADB is the gate: with no transport
    /// the tap starts `enableAdb()` (fetch + connect in one step) and the
    /// window opens as soon as the transport lands — a dead tap with no
    /// feedback was the bug. The pending open times out after 30s so a
    /// failed connect cannot pop the window up minutes later.
    func showMirrorWindow(
        targetPackage: String? = nil,
        pocketed: Bool = false,
        idlePocket: Bool = false
    ) {
        if let targetPackage, !targetPackage.isEmpty {
            Task { [weak model] in
                _ = await model?.appList.loadMirrorAppIcon(package: targetPackage)
            }
        }
        let wantsPocket = pocketed
        // Always-on pocket mode attaches the pocket wedge on launch without
        // starting ADB or scrcpy; mirror starts only when the user opens it.
        // Explicit CLI `adbble mirror` still opens a live mirror.
        if idlePocket && wantsPocket && targetPackage == nil {
            openMirrorWindow(targetPackage: nil, pocketed: true, idlePocket: true)
            return
        }
        guard model.device.isAdbConnected else {
            guard !mirrorAfterAdb else { return }
            model.device.mirrorErrorText = nil
            mirrorPendingTarget = targetPackage
            mirrorPendingPocketed = wantsPocket
            mirrorAfterAdb = true
            model.device.enableAdb()
            observeMirrorAdb()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(30))
                guard let self, self.mirrorAfterAdb else { return }
                self.mirrorAfterAdb = false
                self.mirrorPendingTarget = nil
                self.mirrorPendingPocketed = false
                if !self.model.device.isAdbConnected {
                    self.model.device.mirrorErrorText = "ADB did not connect in 30s"
                }
            }
            return
        }
        openMirrorWindow(targetPackage: targetPackage, pocketed: wantsPocket)
    }

    /// Mirror tile action. With "Always on pocket mode" on, the tile removes
    /// the mirror window while it is shown, and reopens it when it is gone.
    func handleMirrorAction(targetPackage: String?) {
        mirrorSession.requestedAudioOnly = false
        if mirrorSession.isAudioOnly && mirrorSession.isMirroring {
            mirrorSession.stop()
        }
        if targetPackage == nil, model.settings.isMirrorPocketAlwaysEnabled {
            if mirrorPanel?.isVisible == true || model.device.isMirrorLive
                || model.device.isMirrorLaunching || mirrorAfterAdb {
                removePocketMirror()
            } else {
                showMirrorWindow(targetPackage: nil, pocketed: true, idlePocket: true)
            }
            return
        }
        showMirrorWindow(targetPackage: targetPackage)
    }

    func handleAudioOnlyAction() {
        if (mirrorSession.isAudioOnly && mirrorSession.isMirroring)
            || (mirrorSession.requestedAudioOnly && mirrorSession.phase == .checking) {
            mirrorSession.requestedAudioOnly = false
            mirrorSession.startWhenReady = false
            mirrorSession.stop()
            return
        }
        guard model.device.isAdbConnected else {
            model.device.enableAdb()
            model.device.mirrorErrorText = "Connect ADB, then click audio only"
            return
        }
        if model.settings.isMirrorPocketAlwaysEnabled {
            if mirrorPanel?.isVisible == true {
                if !model.device.isMirrorPocketed {
                    mirrorPanel?.setPocketed(true)
                }
            }
            if mirrorSession.isMirroring {
                mirrorSession.stop()
            }
        } else {
            if mirrorPanel?.isVisible == true {
                mirrorPanel?.hide()
            } else if mirrorSession.isMirroring {
                mirrorSession.stop()
            }
        }
        mirrorSession.requestedAudioOnly = true
        mirrorSession.startWhenReady = true
        mirrorSession.start(audioOnly: true)
    }

    func removePocketMirror() {
        mirrorAfterAdb = false
        mirrorPendingTarget = nil
        mirrorPendingPocketed = false
        mirrorPanel?.hide()
        model.device.isMirrorPocketed = false
    }

    /// Live follow of "Always on pocket mode": on opens/pockets the mirror,
    /// off restores an existing pocketed panel to normal.
    func observeMirrorPocketAlways() {
        guard !mirrorPocketAlwaysObserved else { return }
        mirrorPocketAlwaysObserved = true
        withObservationTracking {
            _ = model.settings.isMirrorPocketAlwaysEnabled
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.mirrorPocketAlwaysObserved = false
                if self.model.settings.isMirrorPocketAlwaysEnabled {
                    if self.mirrorPanel?.isVisible == true {
                        self.mirrorPanel?.setPocketed(true)
                    } else {
                        self.showMirrorWindow(targetPackage: nil, pocketed: true, idlePocket: true)
                    }
                } else {
                    self.mirrorPanel?.setPocketed(false)
                }
                self.observeMirrorPocketAlways()
            }
        }
    }

    func syncMirrorLaunchState() {
        let phase = mirrorSession.phase
        let isAudioOnly = mirrorSession.isAudioOnly
        model.device.isAudioOnlyActive = isAudioOnly && (phase == .live || phase == .starting || phase == .checking)
        model.device.setMirrorLive(phase == .live && !isAudioOnly)
        model.device.isMirrorLaunching = !isAudioOnly && (mirrorAfterAdb || phase == .checking || phase == .starting)
        switch phase {
        case .failed(let message):
            model.device.mirrorErrorText = message
        case .needsScrcpy:
            model.device.mirrorErrorText = "scrcpy is missing — brew install scrcpy"
        case .starting, .live:
            model.device.mirrorErrorText = nil
        case .checking, .idle:
            break
        }
    }

    func observeMirrorState() {
        withObservationTracking {
            _ = mirrorSession.phase
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncMirrorLaunchState()
                self.observeMirrorState()
            }
        }
    }

    /// One observation serves both mirror ADB gates: the pending open
    /// (tap with ADB down) and a live run whose transport drops. Re-arms
    /// while either is wanted; `openMirrorWindow` arms the live half.
    func observeMirrorAdb() {
        guard !mirrorAdbObservationArmed else { return }
        mirrorAdbObservationArmed = true
        withObservationTracking {
            _ = model.device.isAdbConnected
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.mirrorAdbObservationArmed = false
                if self.model.device.isAdbConnected {
                    self.mirrorSession.restorePendingDeviceState()
                    if self.mirrorAfterAdb {
                        self.mirrorAfterAdb = false
                        let target = self.mirrorPendingTarget
                        let pocket = self.mirrorPendingPocketed
                        self.mirrorPendingTarget = nil
                        self.mirrorPendingPocketed = false
                        self.openMirrorWindow(targetPackage: target, pocketed: pocket)
                    }
                } else {
                    if self.mirrorSession.isMirroring {
                        self.mirrorSession.handleAdbDisconnect()
                    }
                    if self.mirrorAfterAdb || self.mirrorSession.isMirroring || self.mirrorSession.hasPendingDeviceRestore {
                        self.observeMirrorAdb()
                    }
                }
            }
        }
    }

    func openMirrorWindow(
        targetPackage: String? = nil,
        pocketed: Bool = false,
        idlePocket: Bool = false
    ) {
        let controller = mirrorPanel ?? MirrorPanelController(session: mirrorSession, model: model)
        controller.onReadyToShow = { [weak self] in
            self?.closePopover()
        }
        controller.onOpenMirrorSettings = { [weak self] in
            self?.showSettingsWindow(initialPane: .mirror)
        }
        mirrorPanel = controller
        if !idlePocket && !pocketed, let targetPackage, !targetPackage.isEmpty {
            model.appList.recordMirrorLaunch(targetPackage)
        }
        controller.show(
            targetPackage: targetPackage,
            pocketOnPresent: pocketed,
            idleOnPresent: idlePocket)
        observeMirrorAdb()
    }

    func observeMenuIcon() {
        withObservationTracking {
            applyStatusItem()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeMenuIcon()
            }
        }
    }

    /// The call pill follows `activeCall` through ringing → answered → ended.
    /// Single edge-triggered watcher driving auto-open and auto-close for
    /// every widget registered in `ActivityWidget.all` with `autoOpen == true`.
    func observeWidgets() {
        withObservationTracking {
            _ = ActivityWidget.activeIDs(in: model)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleWidgetActivityChange()
                self.observeWidgets()
            }
        }
    }

    func handleWidgetActivityChange() {
        let currentOrdered = ActivityWidget.activeIDs(in: model)
        let current = Set(currentOrdered)
        let entered = current.subtracting(previousActiveWidgetIDs)
        previousActiveWidgetIDs = current

        let autoOpenIDs = ActivityWidget.autoOpenIDs
        if let targetID = currentOrdered.first(where: {
            entered.contains($0) && autoOpenIDs.contains($0)
                && ($0 != "headlessSync" || model.settings.isFolderSyncAutoOpenEnabled)
        }) {
            widgetFocus.requestedWidgetID = targetID
            if !isMenuBarPanelShown {
                wasAutoOpenedPopover = true
                showPopover(mode: .widgets)
            }
            return
        }

        if wasAutoOpenedPopover && popoverMode == .widgets && current.isEmpty {
            wasAutoOpenedPopover = false
            widgetFocus.requestedWidgetID = nil
            closePopover()
        }
    }
}
