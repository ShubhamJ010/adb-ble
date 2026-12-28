import AppKit
import Observation
import SwiftUI

/// Lightweight bridge letting `AdbBleApp` jump the widget carousel to a
/// specific widget ID without rebuilding the popover.
struct ActivityWidgetPanel: View {
    @Bindable var model: AppModel
    let focus: WidgetFocusState
    var showsEmptyState = false
    let hostWindow: () -> NSWindow?
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    @State var activeIndex: Int = 0
    @State var dragOffset: CGFloat = 0
    @State var isDragging: Bool = false
    @State var viewportWidth: CGFloat = 332
    @State var measuredHeights: [String: CGFloat] = [:]
    @State var hitBox = WeakHitViewBox()
    @State var scrollMonitor: Any?
    @State var settleWork: DispatchWorkItem?
    @State var lastScrollTime: TimeInterval = 0
    @State var scrollVelocity: CGFloat = 0
    @State var isHorizontalLocked: Bool = false
    @State var hasLockedAxis: Bool = false

    static let commitDistance: CGFloat = 54
    static let commitVelocity: CGFloat = 220
    static let edgeDamping: CGFloat = 0.25
    static let settleSpring = Animation.spring(response: 0.30, dampingFraction: 0.84)

    var activeEntries: [(widget: ActivityWidget, view: AnyView)] {
        ActivityWidget.all.compactMap { widget in
            guard let view = widget.makeView(model) else { return nil }
            return (widget, view)
        }
    }

    var activeIDs: [String] {
        ActivityWidget.activeIDs(in: model)
    }

    func normalizedProgress(count: Int) -> CGFloat {
        guard count > 1, viewportWidth > 1 else { return 0 }
        let raw = CGFloat(activeIndex) - dragOffset / viewportWidth
        return min(CGFloat(count - 1), max(0, raw))
    }

    var body: some View {
        let entries = activeEntries
        let ids = entries.map(\.widget.id)
        let progress = normalizedProgress(count: entries.count)
        let activeTint: Color = {
            guard !entries.isEmpty else { return .accentColor }
            let idx = min(entries.count - 1, max(0, Int(progress.rounded())))
            return entries[idx].widget.tint(model)
        }()

        Group {
            if entries.isEmpty {
                if showsEmptyState {
                    NoticeCard(
                        title: "No active widgets",
                        detail: "Calls, transfers, sync, media & notices appear here",
                        symbol: "rectangle.stack",
                        tint: .secondary
                    )
                } else {
                    EmptyView()
                }
            } else if entries.count == 1 {
                entries[0].view
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            } else {
                VStack(spacing: 0) {
                    carouselViewport(entries: entries, progress: progress, activeTint: activeTint)
                        .background(HitViewLocator { hitBox.view = $0 })
                    ElasticSliverIndicator(
                        count: entries.count,
                        progress: progress,
                        tint: activeTint,
                        isDragging: isDragging,
                        onTap: {
                            let next = (activeIndex + 1) % entries.count
                            commitIndex(next, count: entries.count)
                        }
                    )
                    .padding(.top, 5)
                    .padding(.bottom, showsEmptyState ? 0 : -7)
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.16) : Self.settleSpring, value: ids)
        .onChange(of: ids) { _, newIDs in
            // Always clear transient drag locks so losing a widget mid-swipe
            // never strands animations disabled.
            isDragging = false
            dragOffset = 0
            hasLockedAxis = false
            isHorizontalLocked = false
            if newIDs.isEmpty {
                activeIndex = 0
                focus.requestedWidgetID = nil
            } else if let requested = focus.requestedWidgetID {
                if let target = newIDs.firstIndex(of: requested) {
                    activeIndex = target
                } else if activeIndex >= newIDs.count {
                    activeIndex = newIDs.count - 1
                }
                focus.requestedWidgetID = nil
            } else if activeIndex >= newIDs.count {
                activeIndex = newIDs.count - 1
            }
            measuredHeights = measuredHeights.filter { newIDs.contains($0.key) }
        }
        .onChange(of: focus.requestedWidgetID, initial: true) { _, requested in
            applyRequestedFocus(requested)
        }
        .onAppear { startScrollMonitor() }
        .onDisappear { stopScrollMonitor() }
    }

    func applyRequestedFocus(_ requested: String?) {
        guard let requested else { return }
        if let idx = activeIDs.firstIndex(of: requested) {
            let settle = reduceMotion ? Animation.easeOut(duration: 0.16) : Self.settleSpring
            withAnimation(settle) {
                activeIndex = idx
                dragOffset = 0
                isDragging = false
            }
        }
        focus.requestedWidgetID = nil
    }

    @ViewBuilder
    func carouselViewport(
        entries: [(widget: ActivityWidget, view: AnyView)],
        progress: CGFloat,
        activeTint: Color
    ) -> some View {
        let count = entries.count
        let frac = progress - floor(progress)
        let midPeak = sin(frac * .pi)
        let currentHeight = entries.indices.contains(activeIndex)
            ? measuredHeights[entries[activeIndex].widget.id]
            : nil

        GeometryReader { geo in
            let width = max(1, geo.size.width)
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(entries.enumerated()), id: \.element.widget.id) { index, entry in
                    let dist = min(1, abs(progress - CGFloat(index)))
                    // shortcut: card-level depth/blur keeps MediaWidgetView and HeadlessSyncCard untouched
                    entry.view
                        .frame(width: width, alignment: .leading)
                        .background(
                            GeometryReader { slideGeo in
                                Color.clear.preference(
                                    key: ActivitySlideHeightKey.self,
                                    value: [entry.widget.id: slideGeo.size.height]
                                )
                            }
                        )
                        .scaleEffect(reduceMotion ? 1 : (1 - dist * 0.032))
                        .opacity(1 - dist * 0.35)
                        .blur(radius: reduceMotion || dist < 0.02 ? 0 : dist * 1.6)
                }
            }
            .offset(x: reduceMotion ? -CGFloat(activeIndex) * width : (-CGFloat(activeIndex) * width + dragOffset))
            .onAppear { viewportWidth = width }
            .onChange(of: width) { _, next in viewportWidth = next }
        }
        .frame(height: currentHeight)
        .onPreferenceChange(ActivitySlideHeightKey.self) { next in
            guard !next.isEmpty else { return }
            for (id, height) in next where height > 0 {
                if let existing = measuredHeights[id], abs(existing - height) <= 0.5 {
                    continue
                }
                measuredHeights[id] = height
            }
        }
        .overlay {
            if !reduceMotion && count > 1 && midPeak > 0.02 {
                LinearGradient(
                    colors: [.clear, activeTint.opacity(0.32 * midPeak)],
                    startPoint: UnitPoint(x: 0.6, y: 0.5),
                    endPoint: .trailing
                )
                .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .animation(
            isDragging ? nil : (reduceMotion ? .easeOut(duration: 0.16) : Self.settleSpring),
            value: activeIndex
        )
        .animation(reduceMotion ? nil : Self.settleSpring, value: currentHeight)
    }

    // MARK: - Horizontal Scroll Monitor

    func startScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            let count = activeIDs.count
            guard count > 1,
                  let window = hostWindow(),
                  event.window === window,
                  let view = hitBox.view else {
                return event
            }

            if !event.momentumPhase.isEmpty {
                return isHorizontalLocked ? nil : event
            }

            if event.phase.contains(.began) {
                hasLockedAxis = false
                isHorizontalLocked = false
                lastScrollTime = 0
                scrollVelocity = 0
            }

            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                let consumed = isHorizontalLocked
                if isHorizontalLocked {
                    finishSwipe(count: count)
                }
                hasLockedAxis = false
                isHorizontalLocked = false
                return consumed ? nil : event
            }

            let local = view.convert(event.locationInWindow, from: nil)
            if !isHorizontalLocked && !view.bounds.contains(local) {
                return event
            }

            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY

            if !hasLockedAxis {
                guard abs(dx) > 0 || abs(dy) > 0 else { return event }
                hasLockedAxis = true
                isHorizontalLocked = abs(dx) > abs(dy)
            }

            guard isHorizontalLocked else { return event }

            cancelSettle()
            isDragging = true

            let scaled = dx * (event.hasPreciseScrollingDeltas ? 1 : 20)
            var nextOffset = dragOffset + scaled
            let atLeadingEdge = activeIndex == 0 && nextOffset > 0
            let atTrailingEdge = activeIndex == count - 1 && nextOffset < 0
            if atLeadingEdge || atTrailingEdge {
                nextOffset = dragOffset + scaled * Self.edgeDamping
            }
            dragOffset = nextOffset

            let now = ProcessInfo.processInfo.systemUptime
            if lastScrollTime > 0 {
                let dt = max(0.008, now - lastScrollTime)
                let instant = scaled / dt
                scrollVelocity = scrollVelocity * 0.35 + instant * 0.65
            } else {
                scrollVelocity = scaled / 0.016
            }
            lastScrollTime = now

            if event.phase.isEmpty {
                scheduleSettle(count: count)
            }
            return nil
        }
    }

    func stopScrollMonitor() {
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            self.scrollMonitor = nil
        }
        cancelSettle()
    }

    func scheduleSettle(count: Int) {
        cancelSettle()
        let work = DispatchWorkItem {
            finishSwipe(count: count)
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    func cancelSettle() {
        settleWork?.cancel()
        settleWork = nil
    }

    func finishSwipe(count: Int) {
        cancelSettle()
        let offset = dragOffset
        let velocity = scrollVelocity
        var target = activeIndex

        if (offset <= -Self.commitDistance || velocity <= -Self.commitVelocity), activeIndex < count - 1 {
            target = activeIndex + 1
        } else if (offset >= Self.commitDistance || velocity >= Self.commitVelocity), activeIndex > 0 {
            target = activeIndex - 1
        }

        lastScrollTime = 0
        scrollVelocity = 0
        commitIndex(target, count: count)
    }

    func commitIndex(_ target: Int, count: Int) {
        let clamped = min(max(0, count - 1), max(0, target))
        let changed = clamped != activeIndex
        let settle = reduceMotion ? Animation.easeOut(duration: 0.16) : Self.settleSpring
        withAnimation(settle) {
            isDragging = false
            activeIndex = clamped
            dragOffset = 0
        }
        if changed {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
    }
}
