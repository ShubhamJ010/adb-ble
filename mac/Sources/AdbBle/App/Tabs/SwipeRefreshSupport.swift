import AppKit
import SwiftUI

/// Two-finger pull-down on the Notifications history refreshes the forwarded app list.
extension MenuBarView {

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
        guard model.settings.isNotificationsPresented else { return }

        // Momentum events are inertia from a previous flick, never an active pull.
        // Ignoring them prevents scrolling up to the top from triggering a refresh.
        if !event.momentumPhase.isEmpty {
            if event.momentumPhase == .began || event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                swipe.reset()
                swipe.canPullFromTop = true
            }
            return
        }

        let atTop = !isOverNotificationsHistory || isAtHistoryTop()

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
        if isOverNotificationsHistory && (!atTop || !swipe.canPullFromTop) {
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

    /// True when the notifications history list cannot scroll (empty or short) or is at its top.
    func isAtHistoryTop() -> Bool {
        let scroll = notificationsHistoryScroll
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
            model.appList.refreshTopApps()
        }
    }

    /// Light trackpad tick; the pull gesture feels mechanical without any
    /// visible change to the animation.
    func haptic(_ pattern: NSHapticFeedbackManager.FeedbackPattern) {
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }
}
