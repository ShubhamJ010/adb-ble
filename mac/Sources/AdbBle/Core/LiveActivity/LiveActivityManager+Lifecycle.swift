import ActivityKit
import Foundation
import Observation

#if !NO_LIVE_ACTIVITIES
@available(macOS 27.3, *)
extension LiveActivityManager {
    nonisolated static func autoDismissDelay(
        for phase: TransferState.Phase, hasInstall: Bool
    ) -> TimeInterval? {
        switch phase {
        case .succeeded: return hasInstall ? 60 : 6
        case .failed: return 60
        default: return nil
        }
    }

    /// A resting transfer closes itself after a short look at the result
    /// (see `autoDismissDelay`); the pill remains as the fallback UI.
    func start() {
        observeEnablement()
        observe()
        liveActivityLog.debug("activities enabled at launch: \(self.activitiesEnabled, privacy: .public)")
        Task { @MainActor in
            // Activities outlive the process; clear leftovers from a
            // previous run so stale cards never resurrect on launch.
            await self.endOrphanedActivities()
            await self.syncAll()
        }
    }

    func endOrphanedActivities() async {
        let calls = Activity<CallActivityAttributes>.activities
        let transfers = Activity<TransferActivityAttributes>.activities
        guard !calls.isEmpty || !transfers.isEmpty else { return }
        liveActivityLog.debug("ending orphans: call=\(calls.count, privacy: .public) transfer=\(transfers.count, privacy: .public)")
        for activity in calls {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        for activity in transfers {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// The user can switch Live Activities off (or back on) in System
    /// Settings at any time; follow that so the pill takes over or steps back.
    func observeEnablement() {
        let updates = ActivityAuthorizationInfo().activityEnablementUpdates
        Task { @MainActor [weak self] in
            var iterator = updates.makeAsyncIterator()
            while let enabled = await iterator.next() {
                guard let self else { return }
                self.activitiesEnabled = enabled
                liveActivityLog.debug("activities enabled: \(enabled, privacy: .public)")
                await self.syncAll()
            }
        }
    }

    func observe() {
        withObservationTracking {
            _ = model.notifications.activeCall
            _ = model.transferStore.transfer
            _ = model.settings.useLiveActivitiesForPills
            _ = model.appList.iconCacheEpoch
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observe()
                await self.syncAll()
            }
        }
    }

    /// Single-flight sync loop: activity requests await (activation polling,
    /// system replies) while model state keeps changing underneath — a 0.3s
    /// transfer can finish before its activity even starts. Changes during a
    /// sync just set `syncDirty`; the loop re-reads fresh state until clean.
    func syncAll() async {
        if syncInProgress {
            syncDirty = true
            return
        }
        syncInProgress = true
        repeat {
            syncDirty = false
            await syncCall()
            await syncTransfer()
        } while syncDirty
        syncInProgress = false
        // Always notify: a pill may already be on screen from before the
        // activity flag flipped, and refresh is an idempotent guard.
        onStateChanged?()
    }

    // MARK: - Call

    func syncCall() async {
        guard let call = model.notifications.activeCall, call.state != "ended" else {
            resetCall()
            await endCall()
            return
        }
        let identity = [call.name, call.number ?? "", call.notifKey ?? ""].joined(separator: "\u{1F}")
        var isCallRestart = false
        if callIdentity != identity {
            isCallRestart = callActivity != nil
            await endCall()
            resetCall()
            callIdentity = identity
        }
        // Dismissed by the user: stay hidden until the call ends (resetCall).
        if dismissedCall { return }
        if callStartRefused { return }
        guard activitiesEnabled, model.settings.useLiveActivitiesForPills else {
            await endCall()
            return
        }

        let phase = CallActivityPhase(rawValue: call.state) ?? .ringing
        if phase == .active {
            if callAnsweredAt == nil { callAnsweredAt = Date() }
        } else if ringingStartedAt == nil {
            ringingStartedAt = Date()
        }
        let startedAt = callStartedAt(phase: phase)
        prepareCallArt(hash: call.contactHash)
        let content = CallActivityAttributes.ContentState(
            phase: phase,
            startedAt: startedAt,
            contactHash: call.contactHash,
            hasArt: LiveActivityArt.artExists(hash: call.contactHash ?? ""),
            tick: max(0, Int(Date().timeIntervalSince(startedAt)))
        )

        if let activity = callActivity {
            if lastCallContent != content {
                await activity.update(ActivityContent(state: content, staleDate: nil))
                lastCallContent = content
            }
            startCallTickerIfNeeded()
            return
        }

        let attributes = CallActivityAttributes(
            callerName: call.name,
            callerNumber: call.number ?? ""
        )
        do {
            let alert = phase == .ringing && !isCallRestart
                ? AlertConfiguration(title: "Incoming call", body: "\(call.name)", sound: .default)
                : nil
            let activity = try await requestActivity(
                make: { try Self.request(attributes, content: content, alert: alert) },
                endExisting: {
                    for existing in Activity<CallActivityAttributes>.activities {
                        await existing.end(nil, dismissalPolicy: .immediate)
                    }
                }
            )
            callActivity = activity
            lastCallContent = content
            observeCallDismissal(activity)
            startCallTickerIfNeeded()
            liveActivityLog.debug("call activity started")
        } catch {
            liveActivityLog.error("call activity start failed: \(error.localizedDescription, privacy: .public)")
            callStartRefused = true
        }
    }

    /// 1 Hz `activity.update` while a call is live: Mac compact snapshots
    /// ignore timer layers, timelines, and indefinite symbol effects, so
    /// the timer text and waveform bars re-render from `ContentState.tick`.
    func startCallTickerIfNeeded() {
        guard callTickTask == nil else { return }
        callTickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled,
                      let activity = self.callActivity,
                      let call = self.model.notifications.activeCall, call.state != "ended",
                      var content = self.lastCallContent
                else { return }
                let phase = CallActivityPhase(rawValue: call.state) ?? .ringing
                let startedAt = self.callStartedAt(phase: phase)
                content.phase = phase
                content.startedAt = startedAt
                content.tick = max(0, Int(Date().timeIntervalSince(startedAt)))
                if phase == .ringing, content.tick > 60 {
                    // Phone never answered or ended: stop mirroring it.
                    // Stay suppressed so no pill resurrects for this call.
                    self.dismissedCall = true
                    await self.endCall()
                    self.onStateChanged?()
                    return
                }
                if content != self.lastCallContent {
                    await activity.update(ActivityContent(state: content, staleDate: nil))
                    self.lastCallContent = content
                }
            }
        }
    }

    func callStartedAt(phase: CallActivityPhase) -> Date {
        phase == .active ? (callAnsweredAt ?? Date()) : (ringingStartedAt ?? Date())
    }

    func resetCall() {
        callTickTask?.cancel()
        callTickTask = nil
        dismissedCall = false
        callIdentity = nil
        ringingStartedAt = nil
        callAnsweredAt = nil
        lastCallContent = nil
        callStartRefused = false
        artTask?.cancel()
        artTask = nil
        artHash = nil
    }

    func endCall() async {
        callTickTask?.cancel()
        callTickTask = nil
        guard let activity = callActivity else { return }
        callActivity = nil
        await activity.end(nil, dismissalPolicy: .immediate)
    }

    // MARK: - Transfer

    func syncTransfer() async {
        guard let transfer = model.transferStore.transfer else {
            await resetTransfer()
            return
        }
        let transferID = transfer.id.uuidString
        if dismissedTransferID == transferID { return }
        if transferStartRefusedID == transferID { return }
        guard activitiesEnabled, model.settings.useLiveActivitiesForPills else {
            await endTransfer()
            return
        }

        let content = Self.transferContent(for: transfer)
        if let activity = transferActivity, activity.attributes.transferID == transferID {
            // Skip sub-percent progress churn: only phase/percent/text
            // changes are worth an ActivityKit update.
            let isProgressOnlyChange = lastTransferContent?.phase == content.phase
                && lastTransferContent?.percent == content.percent
                && lastTransferContent?.statusText == content.statusText
                && lastTransferContent?.hasInstall == content.hasInstall
            if lastTransferContent != content && !isProgressOnlyChange {
                // Notify once when the phase lands on APK-ready/failed so
                // the card auto-opens expanded; plain updates stay quiet.
                let alert = lastTransferContent?.phase != content.phase
                    ? Self.transferNotification(for: content, displayName: activity.attributes.displayName)
                    : nil
                let activityContent = ActivityContent(state: content, staleDate: nil)
                if let alert {
                    await activity.update(activityContent, alertConfiguration: alert)
                } else {
                    await activity.update(activityContent)
                }
                lastTransferContent = content
            }
        } else {
            await endTransfer()

            let attributes = TransferActivityAttributes(
                transferID: transferID,
                displayName: transfer.displayName,
                isIncoming: transfer.isIncoming,
                isFolder: transfer.isFolder
            )
            let alert = Self.transferNotification(for: content, displayName: transfer.displayName, isStart: true)
            do {
                let activity = try await requestActivity(
                    make: { try Self.request(attributes, content: content, alert: alert) },
                    endExisting: {
                        for existing in Activity<TransferActivityAttributes>.activities {
                            await existing.end(nil, dismissalPolicy: .immediate)
                        }
                    }
                )
                transferActivity = activity
                lastTransferContent = content

                observeTransferDismissal(activity)
                liveActivityLog.debug("transfer activity started")
            } catch {
                liveActivityLog.error("transfer activity start failed: \(error.localizedDescription, privacy: .public)")
                transferStartRefusedID = transferID

                return
            }
        }

        if let delay = Self.autoDismissDelay(
            for: transfer.phase, hasInstall: transfer.installURL != nil) {
            scheduleTerminalEnd(transferID: transferID, after: delay)
        } else if terminalEndTransferID != transferID {
            terminalEndGeneration = nil
            terminalEndTransferID = nil
        }
    }

    nonisolated static func transferContent(for transfer: TransferState) -> TransferActivityAttributes.ContentState {
        let phase: TransferActivityPhase
        let detail: String
        switch transfer.phase {
        case .progress: phase = .progress; detail = transfer.statusText
        case .installing: phase = .installing; detail = transfer.statusText
        case .awaitingAcceptance: phase = .awaitingAcceptance; detail = transfer.statusText
        case .succeeded: phase = .succeeded; detail = transfer.successDetail
        case .failed: phase = .failed; detail = String(transfer.failureDetail.prefix(140))
        }
        return TransferActivityAttributes.ContentState(
            phase: phase,
            percent: transfer.percent,
            fraction: transfer.fraction,
            statusText: transfer.statusText,
            detailText: detail,
            totalBytes: transfer.totalBytes,
            hasInstall: transfer.installURL != nil
        )
    }

}
#endif
