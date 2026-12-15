import ActivityKit
import AppKit
import Foundation
import Observation
import OSLog

private let liveActivityLog = Logger(subsystem: "in.sj010.adbble.mac", category: "LiveActivity")

/// Mac-side owner of the two Live Activities (call, transfer) on macOS 27.3+.
///
/// Mirrors the custom pills: one activity per feature, updated in place, ended
/// when the feature ends. While an activity is live the matching pill is
/// suppressed; when Live Activities are disabled, start is refused, or the
/// user hides an activity, the pill takes over.
@available(macOS 27.3, *)
@MainActor
final class LiveActivityManager {
    private let model: AppModel
    /// Called after any sync that may have changed pill suppression.
    var onStateChanged: (() -> Void)?

    /// Read from `AppDelegate`'s pill sync, which runs on the main thread.
    /// Set optimistically in `observe()`'s onChange (synchronous, before
    /// either observer's async hop runs) so the pill never flashes while
    /// the activity start is in flight; cleared by sync when the start is
    /// refused, the user dismisses, or activities are disabled.
    nonisolated(unsafe) private(set) var suppressesCallPill = false
    nonisolated(unsafe) private(set) var suppressesTransferPill = false

    private var callActivity: Activity<CallActivityAttributes>?
    private var transferActivity: Activity<TransferActivityAttributes>?

    private var lastCallContent: CallActivityAttributes.ContentState?
    private var lastTransferContent: TransferActivityAttributes.ContentState?

    /// Latches set when the user hides/dismisses an activity, so it is not
    /// restarted against their choice. Cleared when the feature ends or a new
    /// call/transfer arrives.
    private var dismissedCall = false
    private var dismissedTransferID: String?

    /// Identity of the call the current activity belongs to. A new call resets
    /// timers and latches.
    private var callIdentity: String?
    private var ringingStartedAt: Date?
    private var callAnsweredAt: Date?

    /// A start the system refused for the current call/transfer is not retried
    /// for that same instance: repeated foreground activation would steal focus
    /// from whatever the person is doing. The pill owns the UI instead.
    private var callStartRefused = false
    private var transferStartRefusedID: String?

    /// How long a resting transfer card stays before it closes itself.
    /// Nil while the transfer is still moving or awaiting a decision.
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
    private var succeededEndGeneration: UUID?
    private var succeededEndTransferID: String?

    private var activitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled

    private var artHash: String?
    private var artTask: Task<Void, Never>?
    private var callTickTask: Task<Void, Never>?

    private var syncInProgress = false
    private var syncDirty = false

    init(model: AppModel) {
        self.model = model
    }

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

    private func endOrphanedActivities() async {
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
    private func observeEnablement() {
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

    private func observe() {
        withObservationTracking {
            _ = model.activeCall
            _ = model.transfer
            _ = model.iconCacheEpoch
        } onChange: { [weak self] in
            self?.suppressesCallPill = true
            self?.suppressesTransferPill = true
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
    private func syncAll() async {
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

    private func syncCall() async {
        guard let call = model.activeCall, call.state != "ended" else {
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
            suppressesCallPill = true
        }
        if dismissedCall || callStartRefused { suppressesCallPill = false; return }
        guard activitiesEnabled else { suppressesCallPill = false; await endCall(); return }

        if call.state == CallActivityPhase.active {
            if callAnsweredAt == nil { callAnsweredAt = Date() }
        } else if ringingStartedAt == nil {
            ringingStartedAt = Date()
        }
        let startedAt = call.state == CallActivityPhase.active ? (callAnsweredAt ?? Date()) : (ringingStartedAt ?? Date())
        prepareCallArt(hash: call.contactHash)
        let content = CallActivityAttributes.ContentState(
            phase: call.state,
            startedAt: startedAt,
            contactHash: call.contactHash,
            hasArt: LiveActivityArt.artExists(kind: "call", hash: call.contactHash ?? ""),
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
        suppressesCallPill = true
        do {
            let activity = try await requestActivity(
                make: {
                    if call.state == CallActivityPhase.ringing && !isCallRestart {
                        return try Activity.request(
                            attributes: attributes,
                            content: ActivityContent(state: content, staleDate: nil),
                            pushType: nil,
                            style: .standard,
                            alertConfiguration: AlertConfiguration(
                                title: "Incoming call",
                                body: "\(call.name)",
                                sound: .default
                            ),
                            start: Date()
                        )
                    }
                    return try Activity.request(
                        attributes: attributes,
                        content: ActivityContent(state: content, staleDate: nil),
                        pushType: nil,
                        style: .standard
                    )
                },
                endExisting: {
                    for existing in Activity<CallActivityAttributes>.activities {
                        await existing.end(nil, dismissalPolicy: .immediate)
                    }
                }
            )
            callActivity = activity
            lastCallContent = content
            suppressesCallPill = true
            observeStateUpdates(activity)
            startCallTickerIfNeeded()
            liveActivityLog.debug("call activity started")
        } catch {
            liveActivityLog.error("call activity start failed: \(error.localizedDescription, privacy: .public)")
            callStartRefused = true
            suppressesCallPill = false
        }
    }

    /// 1 Hz `activity.update` while a call is live: Mac compact snapshots
    /// ignore timer layers, timelines, and indefinite symbol effects, so
    /// the timer text and waveform bars re-render from `ContentState.tick`.
    private func startCallTickerIfNeeded() {
        guard callTickTask == nil else { return }
        callTickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled,
                      let activity = self.callActivity,
                      let call = self.model.activeCall, call.state != "ended",
                      var content = self.lastCallContent
                else { return }
                let startedAt = call.state == CallActivityPhase.active
                    ? (self.callAnsweredAt ?? Date()) : (self.ringingStartedAt ?? Date())
                content.phase = call.state
                content.startedAt = startedAt
                content.tick = max(0, Int(Date().timeIntervalSince(startedAt)))
                if call.state == CallActivityPhase.ringing, content.tick > 60 {
                    // Phone never answered or ended: stop mirroring it in
                    // the Live Activity and let the pill own the call.
                    self.dismissedCall = true
                    self.suppressesCallPill = false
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

    private func resetCall() {
        suppressesCallPill = false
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

    private func endCall() async {
        callTickTask?.cancel()
        callTickTask = nil
        guard let activity = callActivity else { return }
        callActivity = nil
        await activity.end(nil, dismissalPolicy: .immediate)
    }

    // MARK: - Transfer

    private func syncTransfer() async {
        guard let transfer = model.transfer else {
            await resetTransfer()
            return
        }
        let transferID = transfer.id.uuidString
        if dismissedTransferID == transferID || transferStartRefusedID == transferID {
            suppressesTransferPill = false
            return
        }
        guard activitiesEnabled else { suppressesTransferPill = false; await endTransfer(); return }

        let content = Self.transferContent(for: transfer)
        if let activity = transferActivity, activity.attributes.transferID == transferID {
            // Skip sub-percent progress churn: only phase/percent/text
            // changes are worth an ActivityKit update.
            let isProgressOnlyChange = lastTransferContent?.phase == content.phase
                && lastTransferContent?.percent == content.percent
                && lastTransferContent?.statusText == content.statusText
                && lastTransferContent?.hasInstall == content.hasInstall
            if lastTransferContent != content && !isProgressOnlyChange {
                // Alert once when the phase lands on APK-ready/failed so
                // the card auto-opens expanded; plain updates stay quiet.
                let alert = lastTransferContent?.phase != content.phase
                    ? Self.transferAlert(for: content, displayName: activity.attributes.displayName)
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
            suppressesTransferPill = true
            let attributes = TransferActivityAttributes(
                transferID: transferID,
                displayName: transfer.displayName,
                isIncoming: transfer.isIncoming,
                isFolder: transfer.isFolder
            )
            let alert = Self.transferAlert(for: content, displayName: transfer.displayName, isStart: true)
            do {
                let activity = try await requestActivity(
                    make: {
                        let activityContent = ActivityContent(state: content, staleDate: nil)
                        if let alert {
                            return try Activity.request(
                                attributes: attributes,
                                content: activityContent,
                                pushType: nil,
                                style: .standard,
                                alertConfiguration: alert,
                                start: Date()
                            )
                        }
                        return try Activity.request(
                            attributes: attributes,
                            content: activityContent,
                            pushType: nil,
                            style: .standard
                        )
                    },
                    endExisting: {
                        for existing in Activity<TransferActivityAttributes>.activities {
                            await existing.end(nil, dismissalPolicy: .immediate)
                        }
                    }
                )
                transferActivity = activity
                lastTransferContent = content
                suppressesTransferPill = true
                observeStateUpdates(activity)
                liveActivityLog.debug("transfer activity started")
            } catch {
                liveActivityLog.error("transfer activity start failed: \(error.localizedDescription, privacy: .public)")
                transferStartRefusedID = transferID
                suppressesTransferPill = false
                return
            }
        }

        if let delay = Self.autoDismissDelay(
            for: transfer.phase, hasInstall: transfer.installURL != nil) {
            scheduleSucceededEnd(transferID: transferID, after: delay)
        } else if succeededEndTransferID != transferID {
            succeededEndGeneration = nil
            succeededEndTransferID = nil
        }
    }

    nonisolated static func transferContent(for transfer: TransferState) -> TransferActivityAttributes.ContentState {
        let phase: String
        let detail: String
        switch transfer.phase {
        case .progress:
            phase = TransferActivityPhase.progress
            detail = transfer.statusText
        case .installing:
            phase = TransferActivityPhase.installing
            detail = transfer.statusText
        case .awaitingAcceptance:
            phase = TransferActivityPhase.awaitingAcceptance
            detail = transfer.statusText
        case .succeeded:
            phase = TransferActivityPhase.succeeded
            detail = transfer.successDetail
        case .failed:
            phase = TransferActivityPhase.failed
            detail = String(transfer.failureDetail.prefix(140))
        }
        return TransferActivityAttributes.ContentState(
            phase: phase,
            percent: Int((transfer.fraction * 100).rounded()),
            fraction: transfer.fraction,
            statusText: transfer.statusText,
            detailText: detail,
            totalBytes: transfer.totalBytes,
            hasInstall: transfer.installURL != nil
        )
    }

    private func resetTransfer() async {
        suppressesTransferPill = false
        dismissedTransferID = nil
        transferStartRefusedID = nil
        lastTransferContent = nil
        succeededEndGeneration = nil
        succeededEndTransferID = nil
        await endTransfer()
    }

    /// Moments that should pop the card open unsolicited: an APK landed
    /// and is ready to install, or a transfer failed.
    private static func transferAlert(
        for content: TransferActivityAttributes.ContentState,
        displayName: String,
        isStart: Bool = false
    ) -> AlertConfiguration? {
        switch content.phase {
        case TransferActivityPhase.succeeded where content.hasInstall:
            return AlertConfiguration(
                title: "Ready to install", body: "\(displayName)", sound: .default)
        case TransferActivityPhase.failed:
            return AlertConfiguration(
                title: "Transfer failed", body: "\(content.detailText)", sound: .default)
        case TransferActivityPhase.installing:
            return AlertConfiguration(
                title: "Installing on Android", body: "\(displayName)", sound: .default)
        case TransferActivityPhase.awaitingAcceptance where isStart:
            return AlertConfiguration(
                title: "Incoming share", body: "\(displayName)", sound: .default)
        case TransferActivityPhase.progress where isStart:
            return AlertConfiguration(
                title: "\(displayName)", body: "\(content.statusText)", sound: .default)
        default:
            return nil
        }
    }

    private func scheduleSucceededEnd(transferID: String, after seconds: TimeInterval) {
        guard succeededEndTransferID != transferID else { return }
        succeededEndTransferID = transferID
        let generation = UUID()
        succeededEndGeneration = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.succeededEndGeneration == generation,
                  self.transferActivity?.attributes.transferID == transferID else { return }
            // Latch dismissed so a later sync does not restart the ended
            // result card for this same transfer.
            self.dismissedTransferID = transferID
            await self.endTransfer()
            self.onStateChanged?()
        }
    }

    private func endTransfer() async {
        guard let activity = transferActivity else { return }
        transferActivity = nil
        await activity.end(nil, dismissalPolicy: .immediate)
    }

    // MARK: - Activity state (user hide / system end)

    private func observeStateUpdates(_ activity: Activity<CallActivityAttributes>) {
        let id = activity.id
        Task { @MainActor [weak self] in
            // Manual iterators: `for await ... where` over these sequences
            // trips an Xcode 27 frontend crash in availability diagnostics.
            var iterator = activity.activityStateUpdates.makeAsyncIterator()
            while let state = await iterator.next() {
                guard state == .dismissed || state == .ended else { continue }
                guard let self, self.callActivity?.id == id else { return }
                self.callActivity = nil
                self.suppressesCallPill = false
                self.dismissedCall = true
                self.onStateChanged?()
                return
            }
        }
    }

    private func observeStateUpdates(_ activity: Activity<TransferActivityAttributes>) {
        let id = activity.id
        let transferID = activity.attributes.transferID
        Task { @MainActor [weak self] in
            var iterator = activity.activityStateUpdates.makeAsyncIterator()
            while let state = await iterator.next() {
                guard state == .dismissed || state == .ended else { continue }
                guard let self, self.transferActivity?.id == id else { return }
                self.transferActivity = nil
                self.suppressesTransferPill = false
                self.dismissedTransferID = transferID
                self.onStateChanged?()
                return
            }
        }
    }

    // MARK: - Starting an activity

    /// Starts an activity; when the per-target maximum is reached (stale
    /// activities from a crash or a fast transfer swap), ends the existing
    /// ones of that type and retries once.
    private func requestActivity<A: ActivityAttributes>(
        make: () throws -> Activity<A>,
        endExisting: @escaping () async -> Void
    ) async throws -> Activity<A> {
        do {
            return try await requestInForeground(make)
        } catch {
            guard Self.isMaximumActivitiesError(error) else { throw error }
            liveActivityLog.debug("activity limit hit; ending existing activities and retrying")
            await endExisting()
            return try await requestInForeground(make)
        }
    }

    /// ActivityKit accepts a new activity only from an app that is in the
    /// foreground. This accessory app borrows focus for the synchronous
    /// request, then hands activation back. It first tries to become active
    /// without changing its accessory policy (no Dock icon); only if the
    /// system still refuses does it briefly switch to a regular policy.
    private func requestInForeground<A: ActivityAttributes>(_ make: () throws -> Activity<A>) async throws -> Activity<A> {
        if NSApp.isActive,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return try make()
        }
        let previousApp = NSWorkspace.shared.frontmostApplication
        let previousPolicy = NSApp.activationPolicy()
        defer {
            if NSApp.activationPolicy() != previousPolicy {
                NSApp.setActivationPolicy(previousPolicy)
            }
            if let previousApp, previousApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousApp.activate(options: [])
            }
        }
        var lastError: Error = ActivityAuthorizationError.visibility
        for attempt in 0..<3 {
            if attempt == 1, previousPolicy != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            if !NSApp.isActive {
                NSApp.activate()
            }
            await waitUntilFrontmost(milliseconds: attempt == 0 ? 250 : 350)
            // Activation lands asynchronously; give the system a moment to
            // register the app as foreground before asking for the activity.
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 60 : 120))
            do {
                return try make()
            } catch {
                guard Self.isForegroundError(error) else { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    private func waitUntilFrontmost(milliseconds: Int) async {
        let pid = ProcessInfo.processInfo.processIdentifier
        for _ in 0..<(milliseconds / 10) {
            if NSApp.isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func isForegroundError(_ error: Error) -> Bool {
        if let auth = error as? ActivityAuthorizationError, auth == .visibility { return true }
        let text = error.localizedDescription.lowercased()
        return text.contains("not foreground") || text.contains("visibility")
    }

    private static func isMaximumActivitiesError(_ error: Error) -> Bool {
        if let auth = error as? ActivityAuthorizationError, auth == .targetMaximumExceeded { return true }
        return error.localizedDescription.lowercased().contains("maximum number of activities")
    }

    // MARK: - Artwork

    /// Copies the caller's photo into the widget extension container. The
    /// photo may arrive later over the network and the container exists only
    /// after the extension has run once, so a short bounded retry loop runs
    /// while the call stays live; the re-sync then refreshes the activity.
    private func prepareCallArt(hash: String?) {
        guard let hash, !hash.isEmpty else { return }
        guard hash != artHash else { return }
        artHash = hash
        artTask?.cancel()
        artTask = nil
        if LiveActivityArt.artExists(kind: "call", hash: hash),
           !Self.callArtOversized(hash: hash) { return }
        artTask = Task { @MainActor [weak self] in
            for _ in 0..<8 {
                guard let self, !Task.isCancelled, self.model.activeCall?.contactHash == hash else { return }
                if let source = IconCache.shared.cachedContactPhotoURL(for: hash) {
                    if LiveActivityManager.writeCallArt(hash: hash, source: source) {
                        await self.syncAll()
                        return
                    }
                } else {
                    _ = await self.model.loadCallAvatar(hash: hash)
                    guard !Task.isCancelled else { return }
                }
                try? await Task.sleep(for: .milliseconds(700))
            }
            // Photo may land later (slow contact fetch): un-latch so the
            // next sync re-enters instead of showing initials forever.
            if let self, self.artHash == hash { self.artHash = nil }
        }
    }

    /// True when cached art exceeds the compact presentation spec (96px)
    /// and must be rewritten smaller; unreadable files count as oversized.
    static func callArtOversized(hash: String) -> Bool {
        guard let fileName = LiveActivityArt.fileName(kind: "call", hash: hash),
              let directory = LiveActivityArt.directoryFromMainApp(),
              let source = CGImageSourceCreateWithURL(directory.appendingPathComponent(fileName) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int
        else { return true }
        return width > 96
    }

    /// Writes a 96 px copy of the photo into the widget container in one
    /// atomic write and drops other callers' art. Returns true when the file
    /// is in place.
    static func writeCallArt(hash: String, source: URL) -> Bool {
        guard let fileName = LiveActivityArt.fileName(kind: "call", hash: hash),
              let directory = LiveActivityArt.directoryFromMainApp(),
              let image = NSImage(contentsOf: source),
              // Docs: image asset ≤ smallest presentation (compact ~37pt@3x);
              // 160px rendered as grey placeholder in compact, fine expanded.
              let png = resizedPNG(image, maxPixel: 96) else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(fileName)
            try png.write(to: destination, options: .atomic)
            if let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix("call-") && file.lastPathComponent != fileName {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            return true
        } catch {
            liveActivityLog.error("call art write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    static func resizedPNG(_ image: NSImage, maxPixel: CGFloat) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width > 0, cg.height > 0 else { return nil }
        let scale = min(1, maxPixel / CGFloat(max(cg.width, cg.height)))
        let size = CGSize(width: max(1, (CGFloat(cg.width) * scale).rounded()), height: max(1, (CGFloat(cg.height) * scale).rounded()))
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        bitmap.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            .draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
    }
}
