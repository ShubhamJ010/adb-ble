import AppKit
import Observation
import SwiftUI

extension MenuBarView {

    // MARK: - Tab 2: Clipboard

    var clipboardTab: some View {
        VStack(alignment: .leading, spacing: 9) {
            if model.isSmartAutoSync {
                autoSyncDeck
                    .transition(.opacity)
            } else {
                clipActionDeck
                    .transition(.opacity)
            }

            if model.phoneClipboardImageURL != nil && model.phoneClipboardImageThumbnail != nil {
                imageClipDeck
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }

            clipEntryList
        }
        .animation(.easeInOut(duration: 0.22), value: model.isSmartAutoSync)
        .animation(.easeInOut(duration: 0.22), value: model.phoneClipboardImageURL != nil)
    }


    var imageClipDeck: some View {
        ImageClipCard(model: model)
    }


    /// Top section: two minimal glass buttons — Pull (phone → Mac) and Push (Mac → phone).
    var clipActionDeck: some View {
        HStack(spacing: 10) {
            ClipGlassButton(
                systemImage: "arrow.trianglehead.2.clockwise.rotate.90.page.on.clipboard",
                subtext: "Pull",
                tint: .cyan
            ) {
                model.pullClipboard()
            }
            .help("Pull the newest phone clipboard to this Mac")

            ClipGlassButton(
                systemImage: "arrow.up.page.on.clipboard",
                subtext: "Push",
                tint: .indigo
            ) {
                model.pushClipboard()
            }
            .help("Push this Mac's clipboard to the phone")
        }
        .disabled(!model.bluetoothOK || model.isClipOperating)
        .opacity(model.bluetoothOK ? 1 : 0.5)
        .animation(.easeInOut(duration: 0.2), value: model.bluetoothOK)
    }


    /// Composite auto-sync card: replaces Pull / Push while Smart Auto Sync is on
    /// and carries the live link status. The Mac ⇄ phone lane fills the row and
    /// reacts to the link instead of showing a spinner.
    var autoSyncDeck: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Auto Sync")
                    .font(.system(size: 12.5, weight: .semibold))
                Text(model.smartLinkText)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: model.smartLinkText)
            }

            Spacer(minLength: 8)

            HStack(spacing: 7) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .help("This Mac")

                SyncFlowLane(
                    tint: autoSyncTint,
                    isLive: model.isGattConnected,
                    isFlashing: syncFlash
                )

                Image(systemName: "iphone.gen3")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(autoSyncTint)
                    .help(model.deviceName ?? "Phone")
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .background(
            Color.primary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
        )
        .onChange(of: model.clipSyncCount) { _, _ in
            // A clip just arrived from the phone: flash the lane briefly.
            withAnimation(.easeOut(duration: 0.18)) { syncFlash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                withAnimation(.easeOut(duration: 0.35)) { syncFlash = false }
            }
        }
        .help("Auto Sync is on — links and clips move both ways automatically")
    }


    var autoSyncTint: Color {
        switch model.smartLinkPhase {
        case .connected:    return .green
        case .reconnecting: return .orange
        case .sleeping, .off: return .secondary
        }
    }


    var clipEntryList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Clipboard Entries")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !model.clipboardEntries.isEmpty {
                    Text("×\(model.clipboardEntries.count)")
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Label("pull to refresh", systemImage: "arrow.down")
                    .labelStyle(.titleAndIcon)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }

            if model.clipboardEntries.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 22))
                        .foregroundStyle(.tertiary)
                    Text("No clipboard entries yet")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("Pull from the phone or pull to refresh")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 12))
            } else {
                let entries = model.clipboardEntries
                let history = Array(entries.dropFirst())
                let entriesKey = entries.map(\.text)

                VStack(spacing: 7) {
                    // The newest entry sits above the scrolling history container.
                    if let latest = entries.first {
                        ClipEntryCard(entry: latest, isTop: true) {
                            model.copyHistoryItem(latest.text)
                        }
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.985, anchor: .top)),
                            removal: .opacity
                        ))
                    }

                    if history.isEmpty {
                        Text("Older clips will appear here")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 10)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 7) {
                                ForEach(Array(history.enumerated()), id: \.element.text) { offset, entry in
                                    ClipEntryCard(entry: entry, isTop: false) {
                                        model.copyHistoryItem(entry.text)
                                    }
                                    .transition(.opacity)
                                    .animation(
                                        .spring(response: 0.24, dampingFraction: 0.92)
                                            .delay(Double(offset) * 0.012),
                                        value: entriesKey
                                    )
                                }
                            }
                            .padding(.vertical, 3)
                            .background(ScrollViewLocator { historyScroll = $0 })
                        }
                        .frame(height: 164)
                        .scrollIndicators(.never)
                        .onHover { isOverHistory = $0 }
                    }
                }
                .animation(.spring(response: 0.24, dampingFraction: 0.92), value: entriesKey)
            }
        }
        .overlay(alignment: .top) {
            // Floats over the list, so refreshing never shifts the cards.
            refreshBanner
        }
        .overlay(alignment: .bottom) {
            if let error = model.errorText {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .offset(y: 14)
            }
        }
    }


    /// Classic macOS-style pull indicator: the arrow rotates with the pull, then
    /// becomes a spinner while the list reloads and collapses when done.
    var isPullIndicatorVisible: Bool {
        swipe.pullProgress > 0 || model.isRefreshing
    }


    /// Stage wording while the gesture travels: the ring fills, the arrow turns,
    /// and the instruction changes once the pull is far enough to release.
    var pullStageText: String {
        if swipe.pullProgress >= 1 { return "Release to refresh" }
        if swipe.pullProgress >= 0.55 { return "Keep pulling…" }
        return "Pull to refresh"
    }


    /// While the pull runs, show what the link is actually doing. A live log
    /// sentence stands in for "Refreshing…" until the GATT link is up.
    var busyStatusText: String {
        if model.isGattConnected { return "Refreshing…" }
        return model.logs.last?.text ?? "Connecting to phone…"
    }


    var refreshBanner: some View {
        HStack(spacing: 6) {
            if model.isRefreshing {
                ProgressView()
                    .controlSize(.mini)
                Text(busyStatusText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 240, alignment: .leading)
                    .contentTransition(.opacity)
            } else {
                ZStack {
                    Circle()
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1.4)
                    Circle()
                        .trim(from: 0, to: swipe.pullProgress)
                        .stroke(
                            Color.primary.opacity(0.55),
                            style: StrokeStyle(lineWidth: 1.4, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                    Image(systemName: "arrow.down")
                        .font(.system(size: 7, weight: .bold))
                        .rotationEffect(.degrees(Double(swipe.pullProgress) * 180))
                }
                .frame(width: 14, height: 14)
                Text(pullStageText)
                    .contentTransition(.opacity)
            }
        }
        .font(.system(size: 9, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .opacity(isPullIndicatorVisible ? 1 : 0)
        .scaleEffect(isPullIndicatorVisible ? 1 : 0.9, anchor: .top)
        .offset(y: 4 + swipe.pullProgress * 10)
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.12), value: swipe.pullProgress)
        .animation(.spring(response: 0.26, dampingFraction: 0.9), value: isPullIndicatorVisible)
        .animation(.easeInOut(duration: 0.2), value: model.isRefreshing)
        .animation(.easeInOut(duration: 0.2), value: busyStatusText)
    }


    // MARK: - Two-finger pull down → release to refresh

    func startSwipeMonitor() {
        guard swipe.monitor == nil else { return }
        swipe.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            handleScrollEvent(event)
            return event
        }
    }


    func stopSwipeMonitor() {
        if let monitor = swipe.monitor {
            NSEvent.removeMonitor(monitor)
            swipe.monitor = nil
        }
        swipe.reset()
    }


    func handleScrollEvent(_ event: NSEvent) {
        guard model.selectedTab == .clipboard || model.selectedTab == .alerts else { return }
        // Inside the scrolling history, the pull only counts once the list is back at
        // its top; anywhere else in the popover it works regardless.
        let isOverActiveHistory = model.selectedTab == .clipboard ? isOverHistory : isOverAlertsHistory
        if isOverActiveHistory, !isAtHistoryTop() {
            swipe.reset()
            return
        }

        let now = Date()
        if now.timeIntervalSince(swipe.lastEvent) > 0.4 {
            swipe.accumulator = 0
            swipe.armed = false
        }
        swipe.lastEvent = now

        // Two fingers moving down resolve to a negative vertical intent in either
        // scrolling mode (AppKit flips the sign for natural scrolling).
        let direction: CGFloat = event.isDirectionInvertedFromDevice ? -1 : 1
        let delta = event.scrollingDeltaY * direction

        // A lift ends the gesture even when the final event carries no delta.
        let released = event.phase == .ended
            || event.phase == .cancelled
            || event.momentumPhase == .began
        if released {
            releasePull()
            return
        }

        if delta < 0 {
            swipe.accumulator += delta
            if swipe.accumulator <= -PullThreshold {
                if !swipe.armed {
                    // Tick once when the pull arms, so the release point is felt.
                    haptic(.alignment)
                }
                swipe.armed = true
            }
            // Legacy wheels report no gesture phases, so silence means the user
            // let go; phased trackpad gestures wait for the real `.ended` event.
            if event.phase.isEmpty {
                scheduleReleaseCheck()
            }
        } else if delta > 0 {
            // Moving back up cancels the pull; refresh only ever happens on release.
            swipe.reset()
        }
    }


    /// Waits for the fingers to lift (or the gesture to go quiet). A pull that never
    /// reached the threshold springs back; an armed one refreshes on release.
    func scheduleReleaseCheck() {
        swipe.resetWork?.cancel()
        // Views are structs: capture the gate and model by value, not `self` weakly.
        let gate = swipe
        let this = self
        let work = DispatchWorkItem {
            if gate.armed {
                this.releasePull()
            } else {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    gate.reset()
                }
            }
        }
        swipe.resetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
    }


    /// True when the history list cannot scroll (empty or short) or is at its top.
    func isAtHistoryTop() -> Bool {
        let scroll = model.selectedTab == .clipboard ? historyScroll : alertsHistoryScroll
        guard let scroll, let doc = scroll.documentView else { return true }
        let clip = scroll.contentView
        let scrollable = doc.frame.height > clip.frame.height + 0.5
        return !scrollable || clip.bounds.origin.y <= 0.5
    }


    /// Refreshes on release, provided the pull reached the threshold.
    func releasePull() {
        guard swipe.armed, Date().timeIntervalSince(swipe.lastFire) > 1.2 else {
            swipe.reset()
            return
        }
        swipe.lastFire = Date()
        swipe.reset()
        haptic(.levelChange)
        withAnimation(.spring(response: 0.34, dampingFraction: 0.8)) {
            if model.selectedTab == .clipboard {
                model.refreshClipboard()
            } else {
                model.refreshTopApps()
            }
        }
    }


    /// Light trackpad tick; the pull gesture feels mechanical without any
    /// visible change to the animation.
    func haptic(_ pattern: NSHapticFeedbackManager.FeedbackPattern) {
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }
}
