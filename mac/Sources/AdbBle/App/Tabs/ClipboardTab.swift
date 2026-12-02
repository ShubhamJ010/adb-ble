import AppKit
import Observation
import SwiftUI

extension MenuBarView {

    // MARK: - Tab 2: Clipboard

    var clipboardTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            ClipStatusCard(model: model)
            clipFeed
        }
    }

    /// One feed for every clipboard source. The cards grow with the content and
    /// the list scrolls once it would push the popover past the screen; the
    /// status card above it never moves.
    var clipFeed: some View {
        AdaptiveScrollView(maxHeight: feedMaxHeight, isScrollDisabled: model.clipFeed.isEmpty) {
            VStack(spacing: 8) {
                if model.clipFeed.isEmpty {
                    clipFeedEmptyState
                } else {
                    ForEach(model.clipFeed) { item in
                        ClipFeedCard(
                            item: item,
                            isNewest: item.id == model.clipFeed.first?.id,
                            model: model
                        )
                        .transition(
                            .asymmetric(
                                insertion: .move(edge: .top)
                                    .combined(with: .opacity)
                                    .combined(with: .scale(scale: 0.96, anchor: .top)),
                                removal: .opacity
                                    .combined(with: .scale(scale: 0.97, anchor: .top))
                            )
                        )
                    }
                }
            }
            .padding(.vertical, 4)
            .background(ScrollViewLocator { historyScroll = $0 })
            .animation(
                reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                value: model.clipFeed.map(\.id)
            )
        }
        .onHover { isOverHistory = $0 }
        .overlay(alignment: .top) { refreshBanner }
        .overlay(alignment: .bottom) { clipErrorBanner }
    }

    private var feedMaxHeight: CGFloat {
        let visible = screenHeight ?? NSScreen.main?.visibleFrame.height ?? 900
        return max(220, min(400, visible - 300))
    }

    var clipFeedEmptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "rectangle.stack.badge.plus")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text("Nothing copied yet")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("Copy text, a link, or an image on your phone.")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 38)
        .frame(maxWidth: .infinity, minHeight: min(300, feedMaxHeight - 8))
        .background(
            Color.primary.opacity(0.03),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    Color.primary.opacity(0.05),
                    style: StrokeStyle(lineWidth: 0.8, dash: [4, 4])
                )
        )
    }

    @ViewBuilder
    var clipErrorBanner: some View {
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
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.35))
            )
            .padding(.bottom, 2)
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
            if model.selectedTab == .clipboard,
               isOverHistory,
               abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY),
               abs(event.scrollingDeltaX) > 0.5 {
                return nil
            }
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

        // Momentum events are inertia from a previous flick, never an active pull.
        // Ignoring them prevents scrolling up to the top from triggering a refresh.
        if !event.momentumPhase.isEmpty {
            if event.momentumPhase == .began || event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                swipe.reset()
                swipe.canPullFromTop = true
            }
            return
        }

        let isOverActiveHistory = model.selectedTab == .clipboard ? isOverHistory : isOverAlertsHistory
        let atTop = !isOverActiveHistory || isAtHistoryTop()

        if event.phase == .mayBegin || event.phase == .began {
            swipe.canPullFromTop = atTop
            swipe.reset()
            return
        }

        let released = event.phase == .ended || event.phase == .cancelled
        if released {
            swipe.canPullFromTop = true
            releasePull()
            return
        }

        // Inside the scrolling history, the pull only counts if the gesture started
        // at the top and the list is still at the top.
        if isOverActiveHistory && (!atTop || !swipe.canPullFromTop) {
            swipe.reset()
            return
        }

        let now = Date()
        if now.timeIntervalSince(swipe.lastEvent) > 0.4 {
            swipe.accumulator = 0
            swipe.armed = false
        }
        swipe.lastEvent = now

        // In AppKit, positive scrollingDeltaY always means scrolling toward the top
        // (pulling content down), regardless of natural scrolling preference.
        let delta = -event.scrollingDeltaY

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
            // Scrolling down into the list cancels the pull and locks out this gesture.
            if !event.phase.isEmpty {
                swipe.canPullFromTop = false
            }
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
        if !scrollable { return true }
        if doc.isFlipped {
            return clip.bounds.origin.y <= 0.5
        }
        return clip.bounds.origin.y >= doc.frame.height - clip.frame.height - 0.5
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
