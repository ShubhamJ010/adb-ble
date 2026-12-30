import ActivityKit
import AppKit
import Foundation

#if !NO_LIVE_ACTIVITIES
@available(macOS 27.3, *)
extension LiveActivityManager {
    func resetTransfer() async {

        dismissedTransferID = nil
        transferStartRefusedID = nil
        lastTransferContent = nil
        terminalEndGeneration = nil
        terminalEndTransferID = nil
        await endTransfer()
    }

    /// Moments that should pop the card open unsolicited: an APK landed
    /// and is ready to install, or a transfer failed.
    static func transferNotification(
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

    func scheduleTerminalEnd(transferID: String, after seconds: TimeInterval) {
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
            // for this same transfer. AppModel clears model.transferStore.transfer on
            // the same schedule, which resets the latch.
            self.dismissedTransferID = transferID
            await self.endTransfer()
            self.onStateChanged?()
        }
    }

    func endTransfer() async {
        guard let activity = transferActivity else { return }
        transferActivity = nil
        await activity.end(nil, dismissalPolicy: .immediate)
    }

    // MARK: - Activity state (user hide / system end)

    /// `onDismiss` returns false when the activity is no longer current.
    func observeStateUpdates<A: ActivityAttributes>(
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

    func observeCallDismissal(_ activity: Activity<CallActivityAttributes>) {
        let id = activity.id
        observeStateUpdates(activity) { [weak self] in
            guard let self, self.callActivity?.id == id else { return false }
            self.callActivity = nil
            // User hid it: stay hidden until the call ends.
            self.dismissedCall = true
            return true
        }
    }

    func observeTransferDismissal(_ activity: Activity<TransferActivityAttributes>) {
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

    static func request<A: ActivityAttributes>(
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
    func requestActivity<A: ActivityAttributes>(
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
    func requestInForeground<A: ActivityAttributes>(_ make: () throws -> Activity<A>) async throws -> Activity<A> {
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

    func waitUntilFrontmost(milliseconds: Int) async {
        let pid = ProcessInfo.processInfo.processIdentifier
        for _ in 0..<(milliseconds / 10) {
            if NSApp.isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    static func isForegroundError(_ error: Error) -> Bool {
        if let auth = error as? ActivityAuthorizationError, auth == .visibility { return true }
        let text = error.localizedDescription.lowercased()
        return text.contains("not foreground") || text.contains("visibility")
    }

    static func isMaximumActivitiesError(_ error: Error) -> Bool {
        if let auth = error as? ActivityAuthorizationError, auth == .targetMaximumExceeded { return true }
        return error.localizedDescription.lowercased().contains("maximum number of activities")
    }

    // MARK: - Artwork

    /// Copies the caller's photo into the widget extension container. The
    /// photo may arrive later over the network and the container exists only
    /// after the extension has run once, so a short bounded retry loop runs
    /// while the call stays live; the re-sync then refreshes the activity.
    func prepareCallArt(hash: String?) {
        guard let hash, !hash.isEmpty else { return }
        guard hash != artHash else { return }
        artHash = hash
        artTask?.cancel()
        artTask = nil
        artTask = Task { @MainActor [weak self] in
            for _ in 0..<8 {
                guard let self, !Task.isCancelled, self.model.notifications.activeCall?.contactHash == hash else { return }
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
                    _ = await self.model.notifications.loadCallAvatar(hash: hash)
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
