import ActivityKit
import AppKit
import Foundation
import Observation
import OSLog

private let liveActivityLog = Logger(subsystem: "in.sj010.adbble.mac", category: "LiveActivity")

// shortcut: NO_LIVE_ACTIVITIES builds pills-only on pre-27.3 SDKs (CI runners without SDK 27.3); drop guards when hosted runners ship Xcode 27.3.
#if !NO_LIVE_ACTIVITIES
/// Mac-side owner of the two Live Activities (call, transfer) on macOS 27.3+.
///
/// Mirrors the custom pills: one activity per feature, updated in place, ended
/// when the feature ends. On 27.3+ pills never show (gated in `AdbBleApp`),
/// so a disabled/refused/hidden activity simply has no card UI; pills are
/// the pre-27.3 fallback only.
@available(macOS 27.3, *)
@MainActor
final class LiveActivityManager {
    private let model: AppModel
    /// Called after any sync that may have changed pill suppression.
    var onStateChanged: (() -> Void)?

    /// Read from `AppDelegate`'s pill sync, which runs on the main thread.
    /// Set optimistically in `observe()`'s onChange (synchronous, before
    /// either observer's async hop runs) so the call pill never flashes
    /// while the activity start is in flight.
    nonisolated(unsafe) private(set) var suppressesCallPill = false

    /// Up-front pill decision for UI gates: on 27.3+ the transfer pill shows
    /// only when Live Activities are disabled or this transfer's start was
    /// refused. Deliberately not the optimistic flag above — that one is set
    /// from a separate observation callback, and gating `show()` on it let
    /// the pill flash for a frame before suppression landed on drop.
    nonisolated var shouldSuppressTransferPill: Bool {
        guard activitiesEnabled else { return false }
        if let transferID = model.transfer?.id.uuidString {
            if dismissedTransferID == transferID { return true }
            if transferStartRefusedID == transferID { return false }
        }
        return true
    }

    private var callActivity: Activity<CallActivityAttributes>?
    private var transferActivity: Activity<TransferActivityAttributes>?

    private var lastCallContent: CallActivityAttributes.ContentState?
    private var lastTransferContent: TransferActivityAttributes.ContentState?

    /// Latches set when the user hides/dismisses an activity, so it is not
    /// restarted against their choice. Cleared when the feature ends or a new
    /// call/transfer arrives.
    private var dismissedCall = false
    // nonisolated(unsafe): read by the pill gate's nonisolated predicate;
    // written only on the main actor (sync/dismissal paths).
    nonisolated(unsafe) private var dismissedTransferID: String?

    /// Identity of the call the current activity belongs to. A new call resets
    /// timers and latches.
    private var callIdentity: String?
    private var ringingStartedAt: Date?
    private var callAnsweredAt: Date?

    /// A start the system refused for the current call/transfer is not retried
    /// for that same instance: repeated foreground activation would steal focus
    /// from whatever the person is doing. The pill owns the UI instead.
    private var callStartRefused = false
    nonisolated(unsafe) private var transferStartRefusedID: String?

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
    private var terminalEndGeneration: UUID?
    private var terminalEndTransferID: String?

    nonisolated(unsafe) private var activitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled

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
        final class Presence { var call = false; var transfer = false }
        let presence = Presence()
        withObservationTracking {
            presence.call = model.activeCall != nil
            presence.transfer = model.transfer != nil
            _ = model.iconCacheEpoch
        } onChange: { [weak self] in
            // Optimistic for the call pill, scoped to kinds actually
            // present, so an iconCacheEpoch-only bump never flashes a pill
            // away. Mutations are @MainActor, so onChange runs on main too.
            // (Transfer suppression is decided by shouldSuppressTransferPill.)
            if presence.call { self?.suppressesCallPill = true }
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
        // Dismissed by the user: stay hidden (no pill resurrection) until
        // the call ends (resetCall). Refused/disabled: pill owns the UI.
        if dismissedCall { suppressesCallPill = true; return }
        if callStartRefused { suppressesCallPill = false; return }
        guard activitiesEnabled else { suppressesCallPill = false; await endCall(); return }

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
        suppressesCallPill = true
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
            suppressesCallPill = true
            observeCallDismissal(activity)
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
                let phase = CallActivityPhase(rawValue: call.state) ?? .ringing
                let startedAt = self.callStartedAt(phase: phase)
                content.phase = phase
                content.startedAt = startedAt
                content.tick = max(0, Int(Date().timeIntervalSince(startedAt)))
                if phase == .ringing, content.tick > 60 {
                    // Phone never answered or ended: stop mirroring it.
                    // Stay suppressed so no pill resurrects for this call.
                    self.dismissedCall = true
                    self.suppressesCallPill = true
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

    private func callStartedAt(phase: CallActivityPhase) -> Date {
        phase == .active ? (callAnsweredAt ?? Date()) : (ringingStartedAt ?? Date())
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
        if dismissedTransferID == transferID { return }
        if transferStartRefusedID == transferID { return }
        guard activitiesEnabled else { await endTransfer(); return }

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

    private func resetTransfer() async {

        dismissedTransferID = nil
        transferStartRefusedID = nil
        lastTransferContent = nil
        terminalEndGeneration = nil
        terminalEndTransferID = nil
        await endTransfer()
    }

    /// Moments that should pop the card open unsolicited: an APK landed
    /// and is ready to install, or a transfer failed.
    private static func transferNotification(
        for content: TransferActivityAttributes.ContentState,
        displayName: String,
        isStart: Bool = false
    ) -> AlertConfiguration? {
        switch content.phase {
        case .succeeded where content.hasInstall:
            return AlertConfiguration(
                title: "Ready to install", body: "\(displayName)", sound: .default)
        case .succeeded where isStart:
            // Born-succeeded only from the APK already-installed skip:
            // pop the card so the skip is visible, not silent.
            return AlertConfiguration(
                title: "\(displayName)", body: "Already on Android", sound: .default)
        case .failed:
            return AlertConfiguration(
                title: "Transfer failed", body: "\(content.detailText)", sound: .default)
        case .installing:
            return AlertConfiguration(
                title: "Installing on Android", body: "\(displayName)", sound: .default)
        case .awaitingAcceptance where isStart:
            return AlertConfiguration(
                title: "Incoming share", body: "\(displayName)", sound: .default)
        case .progress where isStart:
            return AlertConfiguration(
                title: "\(displayName)", body: "\(content.statusText)", sound: .default)
        default:
            return nil
        }
    }

    private func scheduleTerminalEnd(transferID: String, after seconds: TimeInterval) {
        guard terminalEndTransferID != transferID else { return }
        terminalEndTransferID = transferID
        let generation = UUID()
        terminalEndGeneration = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.terminalEndGeneration == generation,
                  self.transferActivity?.attributes.transferID == transferID else { return }
            // Latch dismissed (and stay pill-suppressed) so a later sync
            // does not restart the ended result card or resurrect the pill
            // for this same transfer. AppModel clears model.transfer on
            // the same schedule, which resets the latch.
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

    /// `onDismiss` returns false when the activity is no longer current.
    private func observeStateUpdates<A: ActivityAttributes>(
        _ activity: Activity<A>, onDismiss: @escaping @MainActor () -> Bool
    ) {
        Task { @MainActor [weak self] in
            // Manual iterators: `for await ... where` over these sequences
            // trips an Xcode 27 frontend crash in availability diagnostics.
            var iterator = activity.activityStateUpdates.makeAsyncIterator()
            while let state = await iterator.next() {
                guard state == .dismissed || state == .ended else { continue }
                guard let self, onDismiss() else { return }
                self.onStateChanged?()
                return
            }
        }
    }

    private func observeCallDismissal(_ activity: Activity<CallActivityAttributes>) {
        let id = activity.id
        observeStateUpdates(activity) { [weak self] in
            guard let self, self.callActivity?.id == id else { return false }
            self.callActivity = nil
            // User hid it: keep the pill suppressed until the call ends.
            self.suppressesCallPill = true
            self.dismissedCall = true
            return true
        }
    }

    private func observeTransferDismissal(_ activity: Activity<TransferActivityAttributes>) {
        let id = activity.id
        let transferID = activity.attributes.transferID
        observeStateUpdates(activity) { [weak self] in
            guard let self, self.transferActivity?.id == id else { return false }
            self.transferActivity = nil
            self.dismissedTransferID = transferID
            return true
        }
    }

    // MARK: - Starting an activity

    private static func request<A: ActivityAttributes>(
        _ attributes: A,
        content: A.ContentState,
        alert: AlertConfiguration?
    ) throws -> Activity<A> {
        let activityContent = ActivityContent(state: content, staleDate: nil)
        if let alert {
            return try Activity.request(
                attributes: attributes, content: activityContent, pushType: nil,
                style: .standard, alertConfiguration: alert, start: Date())
        }
        return try Activity.request(
            attributes: attributes, content: activityContent, pushType: nil, style: .standard)
    }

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
        // No already-frontmost fast path: an accessory app can be frontmost
        // yet still "not foreground" to ActivityKit (policy matters), and
        // returning `try make()` there skipped the regular-policy retry
        // ladder below. Attempt 0 covers the genuinely-active case.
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
                NSApp.activate(ignoringOtherApps: true)
            }
            await waitUntilFrontmost(milliseconds: attempt == 0 ? 250 : 350)
            // Activation lands asynchronously; give the system a moment to
            // register the app as foreground before asking for the activity.
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 60 : 120))
            do {
                return try make()
            } catch {
                guard Self.isForegroundError(error) else { throw error }
                let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
                liveActivityLog.debug("attempt \(attempt, privacy: .public) foreground failed: active=\(NSApp.isActive, privacy: .public) frontPid=\(frontPid, privacy: .public) selfPid=\(ProcessInfo.processInfo.processIdentifier, privacy: .public)")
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
        artTask = Task { @MainActor [weak self] in
            for _ in 0..<8 {
                guard let self, !Task.isCancelled, self.model.activeCall?.contactHash == hash else { return }
                // Decode/resize/write off-main (AGENTS.md: never block main).
                if LiveActivityArt.artExists(hash: hash),
                   await Task.detached(priority: .utility, operation: {
                       !LiveActivityManager.callArtOversized(hash: hash)
                   }).value {
                    return
                }
                if let source = IconCache.shared.cachedContactPhotoURL(for: hash) {
                    let written = await Task.detached(priority: .utility, operation: {
                        LiveActivityManager.writeCallArt(hash: hash, source: source)
                    }).value
                    if written {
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
    nonisolated static func callArtOversized(hash: String) -> Bool {
        guard let fileName = LiveActivityArt.fileName(hash: hash),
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
    nonisolated static func writeCallArt(hash: String, source: URL) -> Bool {
        guard let fileName = LiveActivityArt.fileName(hash: hash),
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

    nonisolated static func resizedPNG(_ image: NSImage, maxPixel: CGFloat) -> Data? {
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
#endif
