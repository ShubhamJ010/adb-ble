import ActivityKit
import AppKit
import Foundation
import OSLog

private let liveActivityLog = Logger(subsystem: "in.sj010.adbble.mac", category: "LiveActivity")

/// Mac-side owner of the two Live Activities (call, transfer).
/// Mirrors the custom pills' state: one activity per feature, updated in
/// place, ended when the feature ends. When an activity is running the
/// matching custom pill is suppressed; when Live Activities are disabled,
/// not yet available, or the user hides an activity, the pill takes over.
@available(macOS 27.3, *)
final class LiveActivityManager {
    private let model: AppModel
    /// Called after any sync that may have changed pill suppression.
    var onStateChanged: (() -> Void)?

    private(set) var isCallActivityActive = false
    private(set) var isTransferActivityActive = false

    private var callActivity: Activity<CallActivityAttributes>?
    private var transferActivity: Activity<TransferActivityAttributes>?

    private var lastCallContent: CallActivityAttributes.ContentState?
    private var lastTransferContent: TransferActivityAttributes.ContentState?

    /// Latches set when the user hides/dismisses an activity, so we do not
    /// immediately restart it against their choice. Cleared when the
    /// underlying feature ends (or a new transfer/call arrives).
    private var dismissedCall = false
    private var dismissedTransferID: String?

    private var ringingStartedAt: Date?
    private var callAnsweredAt: Date?
    private var artFetchInFlight: Set<String> = []
    private var succeededEndGeneration: UUID?

    /// ActivityKit refuses `request` unless the target app is foreground
    /// ("Target is not foreground") — even for scheduled starts. This
    /// accessory app briefly activates itself (the popover already does
    /// this), runs the synchronous request, then hands activation back.
    /// Starts an activity; if the system rejects because stale activities
    /// exhausted the per-target maximum, ends all existing ones of that
    /// type and retries once.
    private func requestWithOrphanCleanup<A: ActivityAttributes>(
        _ make: () throws -> Activity<A>
    ) async throws -> Activity<A> {
        do {
            return try await withForeground(make)
        } catch {
            for activity in Activity<A>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            return try await withForeground(make)
        }
    }

    private func withForeground<T>(_ body: () throws -> T) async rethrows -> T {
        let bundleID = Bundle.main.bundleIdentifier
        let previous = NSWorkspace.shared.frontmostApplication
        let needsActivation = previous?.bundleIdentifier != bundleID
        // Accessory (LSUIElement) apps may never count as a foreground
        // "target" for ActivityKit; brief regular policy for the request.
        let previousPolicy = NSApp.activationPolicy()
        if previousPolicy != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if needsActivation {
            NSApp.activate()
            // Activation lands async; wait until we really are frontmost
            // (bounded, then try anyway — the pill remains as fallback).
            for _ in 0..<100 {
                if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        defer {
            if needsActivation, let previous, previous.bundleIdentifier != bundleID {
                previous.activate(options: [])
            }
            if previousPolicy != .regular {
                NSApp.setActivationPolicy(previousPolicy)
            }
        }
        return try body()
    }

    init(model: AppModel) {
        self.model = model
    }

    func start() {
        observe()
        Task { @MainActor in
            // Activities outlive the process; clear leftovers from a
            // previous run so stale cards never resurrect on launch.
            await self.endOrphanedActivities()
            await self.syncAll()
        }
    }

    private func endOrphanedActivities() async {
        for activity in Activity<CallActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        for activity in Activity<TransferActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func observe() {
        withObservationTracking {
            _ = model.activeCall
            _ = model.transfer
            _ = model.iconCacheEpoch
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observe()
                await self.syncAll()
            }
        }
    }

    private var activitiesEnabled: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    private var syncInProgress = false
    private var syncDirty = false

    /// Single-flight sync loop: activity requests await (activation polling,
    /// system replies) while model state keeps changing underneath — a
    /// 0.3s transfer can finish before its activity even starts. Concurrent
    /// syncs used to race and land stale content that never refreshed.
    /// Here, changes during a sync just set `syncDirty`; the loop re-reads
    /// fresh model state until clean.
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
            dismissedCall = false
            ringingStartedAt = nil
            callAnsweredAt = nil
            lastCallContent = nil
            await endCall()
            return
        }
        if dismissedCall { return }
        guard activitiesEnabled else { await endCall(); return }

        if call.state == "active" {
            if callAnsweredAt == nil { callAnsweredAt = Date() }
        } else if ringingStartedAt == nil {
            ringingStartedAt = Date()
        }
        let startedAt = call.state == "active" ? (callAnsweredAt ?? Date()) : (ringingStartedAt ?? Date())
        let content = CallActivityAttributes.ContentState(phase: call.state, startedAt: startedAt)
        copyAndFetchArt(kind: "call", hash: call.contactHash)

        if let activity = callActivity {
            if lastCallContent != content {
                await activity.update(ActivityContent(state: content, staleDate: nil))
                lastCallContent = content
            }
            return
        }

        let attributes = CallActivityAttributes(
            callerName: call.name,
            callerNumber: call.number ?? "Incoming call",
            contactHash: call.contactHash
        )
        do {
            let activity = try await requestWithOrphanCleanup {
                try Activity.request(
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
            callActivity = activity
            lastCallContent = content
            isCallActivityActive = true
            observeStateUpdates(id: activity.id, kind: "call")
        } catch {
            liveActivityLog.error("call activity start failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func endCall() async {
        guard let activity = callActivity else { isCallActivityActive = false; return }
        callActivity = nil
        isCallActivityActive = false
        await activity.end(nil, dismissalPolicy: .immediate)
    }

    // MARK: - Transfer

    private func syncTransfer() async {
        guard let transfer = model.transfer else {
            dismissedTransferID = nil
            lastTransferContent = nil
            succeededEndGeneration = nil
            await endTransfer()
            return
        }
        let transferID = transfer.id.uuidString
        if dismissedTransferID == transferID { return }
        guard activitiesEnabled else { await endTransfer(); return }

        let content = Self.transferContent(for: transfer)
        if let activity = transferActivity, activity.attributes.transferID == transferID {
            if lastTransferContent != content {
                await activity.update(ActivityContent(state: content, staleDate: nil))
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
            do {
                let activity = try await requestWithOrphanCleanup {
                    try Activity.request(
                        attributes: attributes,
                        content: ActivityContent(state: content, staleDate: nil),
                        pushType: nil,
                        style: .standard,
                        alertConfiguration: AlertConfiguration(
                            title: "\(transfer.displayName)",
                            body: "\(transfer.statusText)",
                            sound: .default
                        ),
                        start: Date()
                    )
                }
                transferActivity = activity
                lastTransferContent = content
                isTransferActivityActive = true
                observeStateUpdates(id: activity.id, kind: "transfer")
            } catch {
                liveActivityLog.error("transfer activity start failed: \(error.localizedDescription, privacy: .public)")
                // No return: the sync loop re-reads fresh state (the
                // transfer may already have succeeded/failed by now).
            }
        }

        if transfer.phase == .succeeded {
            scheduleSucceededEnd(transferID: transferID)
        } else {
            succeededEndGeneration = nil
        }
    }

    static func transferContent(for transfer: TransferState) -> TransferActivityAttributes.ContentState {
        let phase: String
        let detail: String
        switch transfer.phase {
        case .progress:
            phase = "progress"; detail = transfer.statusText
        case .installing:
            phase = "installing"; detail = "Installing on Android…"
        case .awaitingAcceptance:
            phase = "awaitingAcceptance"; detail = transfer.statusText
        case .succeeded:
            phase = "succeeded"; detail = transfer.successDetail
        case .failed:
            phase = "failed"; detail = String(transfer.failureDetail.prefix(140))
        }
        return TransferActivityAttributes.ContentState(
            phase: phase,
            percent: Int((transfer.fraction * 100).rounded()),
            fraction: transfer.fraction,
            statusText: transfer.statusText,
            detailText: detail,
            completedBytes: transfer.completedBytes,
            totalBytes: transfer.totalBytes,
            hasInstall: transfer.installURL != nil
        )
    }

    private func scheduleSucceededEnd(transferID: String) {
        let generation = UUID()
        succeededEndGeneration = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, self.succeededEndGeneration == generation,
                  self.transferActivity?.attributes.transferID == transferID else { return }
            await self.endTransfer()
            self.onStateChanged?()
        }
    }

    private func endTransfer() async {
        guard let activity = transferActivity else { isTransferActivityActive = false; return }
        transferActivity = nil
        isTransferActivityActive = false
        await activity.end(nil, dismissalPolicy: .immediate)
    }

    // MARK: - Activity state (user hide / system end)

    private func observeStateUpdates(id: String, kind: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Manual iterators: `for await ... where` over these sequences
            // trips an Xcode 27 frontend crash in availability diagnostics.
            switch kind {
            case "call":
                guard let activity = self.callActivity, activity.id == id else { return }
                var iterator = activity.activityStateUpdates.makeAsyncIterator()
                while let state = await iterator.next() {
                    guard state == .dismissed || state == .ended else { continue }
                    guard self.callActivity?.id == id else { return }
                    self.callActivity = nil
                    self.isCallActivityActive = false
                    self.dismissedCall = true
                    self.onStateChanged?()
                    return
                }
            default:
                guard let activity = self.transferActivity, activity.id == id else { return }
                var iterator = activity.activityStateUpdates.makeAsyncIterator()
                while let state = await iterator.next() {
                    guard state == .dismissed || state == .ended else { continue }
                    guard self.transferActivity?.id == id else { return }
                    self.dismissedTransferID = self.transferActivity?.attributes.transferID
                    self.transferActivity = nil
                    self.isTransferActivityActive = false
                    self.onStateChanged?()
                    return
                }
            }
        }
    }

    // MARK: - Artwork

    /// Copies a resized artwork file into the widget extension container so
    /// the Live Activity views can read it. No-op when not cached yet.
    private func copyArt(kind: String, hash: String?, source: URL?) {
        guard let hash, let source,
              let fileName = LiveActivityArt.fileName(kind: kind, hash: hash),
              let image = NSImage(contentsOf: source),
              let png = Self.resizedPNG(image, maxPixel: 128) else { return }
        let dir = LiveActivityArt.directoryFromMainApp()
        let destination = dir.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let temp = dir.appendingPathComponent(fileName + ".tmp")
            try png.write(to: temp, options: .atomic)
            try FileManager.default.replaceItem(at: destination, withItemAt: temp, backupItemName: nil, options: [], resultingItemURL: nil)
        } catch {
            liveActivityLog.error("art copy failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func copyAndFetchArt(kind: String, hash: String?) {
        guard let hash else { return }
        copyArt(kind: kind, hash: hash, source: IconCache.shared.cachedContactPhotoURL(for: hash))
        guard IconCache.shared.cachedContactPhotoURL(for: hash) == nil, !artFetchInFlight.contains(hash) else { return }
        artFetchInFlight.insert(hash)
        Task { @MainActor [weak self] in
            _ = await self?.model.loadCallAvatar(hash: hash)
            self?.copyArt(kind: kind, hash: hash, source: IconCache.shared.cachedContactPhotoURL(for: hash))
            // Re-render the activity so the widget picks up the new file.
            if let activity = self?.callActivity, let content = self?.lastCallContent {
                await activity.update(ActivityContent(state: content, staleDate: nil))
            }
            self?.artFetchInFlight.remove(hash)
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
