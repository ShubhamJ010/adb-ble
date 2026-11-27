import AppKit
import Observation
import SwiftUI

extension MenuBarView {

    // MARK: - Tab 2: Clipboard

    var clipboardTab: some View {
        VStack(alignment: .leading, spacing: 9) {
            if model.isSmartAutoSync {
                autoSyncDeck
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            } else {
                clipActionDeck
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }

            if model.phoneClipboardImageURL != nil && model.phoneClipboardImageThumbnail != nil {
                imageClipDeck
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }

            clipEntryList
        }
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: model.isSmartAutoSync)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88), value: model.phoneClipboardImageURL != nil)
    }


    /// Gate on with the phone screen off: the newest clip stays on the Mac and
    /// nothing is sent until the screen wakes.
    var isClipHolding: Bool {
        model.isClipScreenGateEnabled && model.isGattConnected && !model.isPhoneScreenOn
    }


    var imageClipDeck: some View {
        ImageClipCard(model: model)
    }


    /// Top section: two minimal glass buttons — Pull (phone → Mac) and Push (Mac → phone).
    var clipActionDeck: some View {
        GlassGroup(spacing: 10) {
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
                Text("Clipboard")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)

                HStack(spacing: 4) {
                    Text(isClipHolding ? "Holding" : "Syncing")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isClipHolding ? Color.orange : Color.green)
                        .lineLimit(1)
                    if isClipHolding {
                        HelpTooltip(
                            tooltip: "Turn on your phone screen to send clipboard items from Mac to phone, or turn off “Copy Only When Screen On” in Settings → Clipboard Sync."
                        )
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: isClipHolding)

            Spacer(minLength: 8)

            HStack(spacing: 7) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .help("This Mac")

                SyncFlowLane(
                    tint: isClipHolding ? Color.orange : .green,
                    isLive: isClipHolding ? false : model.isGattConnected,
                    isFlashing: syncFlash,
                    isHolding: isClipHolding
                )

                Image(systemName: "iphone.gen3")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isClipHolding ? Color.orange : autoSyncTint)
                    .help(model.deviceName ?? "Phone")
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .background(
            Color.primary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
        )
        .onChange(of: model.clipSyncCount) { _, _ in
            // A clip just arrived from the phone: flash the lane briefly.
            withAnimation(.easeOut(duration: 0.18)) { syncFlash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                withAnimation(.easeOut(duration: 0.35)) { syncFlash = false }
            }
        }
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
                Text("CLIPBOARD ENTRIES")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                if !model.clipboardEntries.isEmpty {
                    Text("×\(model.clipboardEntries.count)")
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            }

            if model.clipboardEntries.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 22))
                        .foregroundStyle(.tertiary)
                    Text("No clipboard entries yet")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("Pull down to refresh")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
                let presentation = model.errorPresentation
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(presentation?.title ?? "Something went wrong")
                            .font(.system(size: 10, weight: .semibold))
                        Text(presentation?.detail ?? error)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(Color.orange.opacity(0.35))
                )
                .offset(y: 32)
            }
        }
    }


    /// Same pull pill as the Alerts tab: one shared indicator, no bespoke stages.
    var refreshBanner: some View {
        PullRefreshIndicator(progress: swipe.pullProgress, isRefreshing: model.isRefreshing)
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
