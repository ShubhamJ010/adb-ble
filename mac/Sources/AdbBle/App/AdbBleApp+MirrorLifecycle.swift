import AppKit
import Carbon.HIToolbox
import CoreServices
import SwiftUI

@MainActor
extension AppDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            // Finder double-click on an .apk: install it on the phone.
            if url.isFileURL {
                if url.pathExtension.lowercased() == "apk" {
                    model.installAPK(url)
                }
                continue
            }
            switch url.host {
            case "pull":
                model.pullClipboard()
            case "push":
                model.pushClipboard()
            case "refresh":
                model.refreshClipboard()
            case "mount":
                model.toggleStorageMount()
            case "share":
                model.ingestShareURL(url)
            case "download-shares":
                model.downloadAllShares()
            case "call":
                // Live Activity card buttons (adbble:// links; see
                // LiveActivityURL for why these are not App Intents).
                if let action = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "action" })?.value {
                    model.respondToCall(action)
                }
            case "transfer":
                if let action = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "action" })?.value {
                    switch action {
                    case "cancel": model.cancelTransfer()
                    case "accept": model.acceptPendingShares()
                    case "reject": model.rejectPendingShares()
                    case "retry": model.retryTransfer()
                    case "install": model.installSharedAPK()
                    case "finder": model.revealTransferInFinder()
                    case "dismiss": model.dismissTransfer()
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
                _ = await model?.loadMirrorAppIcon(package: targetPackage)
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
        guard model.isAdbConnected else {
            guard !mirrorAfterAdb else { return }
            model.mirrorErrorText = nil
            mirrorPendingTarget = targetPackage
            mirrorPendingPocketed = wantsPocket
            mirrorAfterAdb = true
            model.enableAdb()
            observeMirrorAdb()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(30))
                guard let self, self.mirrorAfterAdb else { return }
                self.mirrorAfterAdb = false
                self.mirrorPendingTarget = nil
                self.mirrorPendingPocketed = false
                if !self.model.isAdbConnected {
                    self.model.mirrorErrorText = "ADB did not connect in 30s"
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
        if targetPackage == nil, model.isMirrorPocketAlwaysEnabled {
            if mirrorPanel?.isVisible == true || model.isMirrorLive
                || model.isMirrorLaunching || mirrorAfterAdb {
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
        guard model.isAdbConnected else {
            model.enableAdb()
            model.mirrorErrorText = "Connect ADB, then click audio only"
            return
        }
        if model.isMirrorPocketAlwaysEnabled {
            if mirrorPanel?.isVisible == true {
                if !model.isMirrorPocketed {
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
        model.isMirrorPocketed = false
    }

    /// Live follow of "Always on pocket mode": on opens/pockets the mirror,
    /// off restores an existing pocketed panel to normal.
    func observeMirrorPocketAlways() {
        guard !mirrorPocketAlwaysObserved else { return }
        mirrorPocketAlwaysObserved = true
        withObservationTracking {
            _ = model.isMirrorPocketAlwaysEnabled
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.mirrorPocketAlwaysObserved = false
                if self.model.isMirrorPocketAlwaysEnabled {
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
        model.isAudioOnlyActive = isAudioOnly && (phase == .live || phase == .starting || phase == .checking)
        model.setMirrorLive(phase == .live && !isAudioOnly)
        model.isMirrorLaunching = !isAudioOnly && (mirrorAfterAdb || phase == .checking || phase == .starting)
        switch phase {
        case .failed(let message):
            model.mirrorErrorText = message
        case .needsScrcpy:
            model.mirrorErrorText = "scrcpy is missing — brew install scrcpy"
        case .starting, .live:
            model.mirrorErrorText = nil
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
            _ = model.isAdbConnected
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.mirrorAdbObservationArmed = false
                if self.model.isAdbConnected {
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
        if !idlePocket, let targetPackage, !targetPackage.isEmpty {
            model.recordMirrorLaunch(targetPackage)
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
                && ($0 != "headlessSync" || model.isFolderSyncAutoOpenEnabled)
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

    /// Menu bar treatment:
    /// - transient sound-profile notification when ringer/DND changes
    /// - charging / on battery: battery glyph + percentage (plus `· unread` with bell.badge when unread BLE notifications > 0);
    ///   with phone DND on, a purple moon overlaps the glyph's top-right corner
    /// - Basic BLE without battery telemetry + unread BLE notifications: bell.badge + unread count
    /// - no telemetry yet: the connection glyph only
}
