import AppKit
import Observation
import SwiftUI

/// Lightweight bridge letting `AdbBleApp` jump the widget carousel to a
/// specific widget ID without rebuilding the popover.
@Observable
final class WidgetFocusState {
    var requestedWidgetID: String?
}

/// Single descriptor for an activity-bound widget shown in `MenuBarView` and
/// the standalone `⌃⌘W` widgets popover. Adding a future widget only requires
/// appending one entry to `all`.
struct ActivityWidget: Identifiable {
    let id: String
    /// When true, transitioning from inactive to active auto-opens `.widgets`.
    let autoOpen: Bool
    /// Cheap presence check so observation never allocates SwiftUI view trees.
    let isActive: (AppModel) -> Bool
    let tint: (AppModel) -> Color
    let makeView: (AppModel) -> AnyView?

    init(
        id: String,
        autoOpen: Bool = false,
        isActive: @escaping (AppModel) -> Bool,
        tint: @escaping (AppModel) -> Color,
        makeView: @escaping (AppModel) -> AnyView?
    ) {
        self.id = id
        self.autoOpen = autoOpen
        self.isActive = isActive
        self.tint = tint
        self.makeView = makeView
    }

    static func activeIDs(in model: AppModel) -> [String] {
        all.compactMap { $0.isActive(model) ? $0.id : nil }
    }

    static let autoOpenIDs: Set<String> = Set(all.filter(\.autoOpen).map(\.id))

    static let all: [ActivityWidget] = [
        ActivityWidget(
            id: "call",
            autoOpen: true,
            isActive: { model in
                !model.usesLiveActivities && model.activeCall.map { $0.state != "ended" } == true
            },
            tint: { _ in .green },
            makeView: { model in
                guard !model.usesLiveActivities,
                      let call = model.activeCall, call.state != "ended" else { return nil }
                return AnyView(CallWidgetCard(call: call, model: model))
            }
        ),
        ActivityWidget(
            id: "transfer",
            autoOpen: true,
            isActive: { model in !model.usesLiveActivities && model.transfer != nil },
            tint: { model in
                switch model.transfer?.phase {
                case .succeeded: return .green
                case .failed: return .red
                default: return .accentColor
                }
            },
            makeView: { model in
                guard !model.usesLiveActivities, let transfer = model.transfer else { return nil }
                return AnyView(TransferWidgetCard(transfer: transfer, model: model))
            }
        ),
        ActivityWidget(
            id: "headlessSync",
            autoOpen: true,
            isActive: { model in
                model.folderSyncBanner != nil
                    || (model.isGattConnected
                        && model.isStorageHeadless
                        && (model.storageSyncActive || model.storageSyncDone))
            },
            tint: { model in
                if let banner = model.folderSyncBanner {
                    return Color(nsColor: banner.status.nsColor)
                }
                return model.storageSyncDone ? .green : .teal
            },
            makeView: { model in
                if let banner = model.folderSyncBanner {
                    return AnyView(
                        HeadlessSyncCard(
                            bytes: Int64(banner.fileCount ?? 0),
                            folder: banner.name,
                            download: banner.mode == .pull,
                            rate: nil,
                            isDone: banner.status != .syncing,
                            url: nil,
                            isBusy: false,
                            statusText: banner.detail,
                            tintOverride: Color(nsColor: banner.status.nsColor),
                            actionTitle: "Dismiss",
                            isBidirectional: banner.mode == .bisync,
                            onStop: { model.dismissFolderSyncBanner() }
                        )
                        .widgetCardSurface(cornerRadius: 16)
                    )
                }
                guard model.isGattConnected,
                      model.isStorageHeadless && (model.storageSyncActive || model.storageSyncDone) else {
                    return nil
                }
                return AnyView(
                    HeadlessSyncCard(
                        bytes: model.storageSyncBytes,
                        folder: model.storageSyncFolder.map { model.storageSyncMulti ? "\($0)…" : $0 },
                        download: model.storageSyncDownload,
                        rate: model.storageSyncRate,
                        isDone: model.storageSyncDone,
                        url: model.storageServer?.loopbackURL,
                        isBusy: model.isStorageBusy,
                        onStop: { model.unmountStorage() }
                    )
                    .widgetCardSurface(cornerRadius: 16)
                )
            }
        ),
        ActivityWidget(
            id: "media",
            isActive: { model in model.isGattConnected && model.mediaState != nil },
            tint: { model in
                guard let artHash = model.mediaState?.artHash,
                      let art = IconCache.shared.cachedAlbumArtImage(for: artHash),
                      let color = art.dominantBleedColor else {
                    return .accentColor
                }
                return color
            },
            makeView: { model in
                guard model.isGattConnected, let media = model.mediaState else { return nil }
                return AnyView(MediaWidgetView(media: media, model: model))
            }
        ),
        ActivityWidget(
            id: "noticeCaffeinate",
            isActive: { model in model.caffeinateExpiresAt != nil },
            tint: { _ in .orange },
            makeView: { model in
                guard let expiresAt = model.caffeinateExpiresAt else { return nil }
                return AnyView(
                    CaffeinateNoticeCard(expiresAt: expiresAt) {
                        model.stopCaffeinate(reason: "user stop")
                    }
                )
            }
        ),
        ActivityWidget(
            id: "noticePhoneUpdate",
            isActive: { model in
                if case .idle = model.phoneUpdateState { return false }
                return true
            },
            tint: { model in
                switch model.phoneUpdateState {
                case .updated: return .green
                case .failed: return .orange
                default: return .blue
                }
            },
            makeView: { model in
                switch model.phoneUpdateState {
                case .idle:
                    return nil
                case .updating(let phase):
                    return AnyView(
                        NoticeCard(
                            title: "Updating Android app",
                            detail: phase,
                            symbol: nil,
                            tint: .blue,
                            showsSpinner: true
                        )
                    )
                case .updated:
                    return AnyView(
                        NoticeCard(
                            title: "Android app updated",
                            detail: "Version \(SetupConfig.bundledAppVersionName) is now running",
                            symbol: "checkmark.circle.fill",
                            tint: .green,
                            action: ("Done", { model.phoneUpdateState = .idle }),
                            autoDismissAfter: 5,
                            onDismiss: { model.phoneUpdateState = .idle }
                        )
                    )
                case .failed(let message):
                    return AnyView(
                        NoticeCard(
                            title: "Update failed",
                            detail: message,
                            symbol: "exclamationmark.circle.fill",
                            tint: .orange,
                            action: ("Retry", { Task { await model.updatePhoneApp() } }),
                            autoDismissAfter: 8,
                            onDismiss: { model.phoneUpdateState = .idle }
                        )
                    )
                }
            }
        ),
        ActivityWidget(
            id: "noticeError",
            isActive: { model in model.errorPresentation != nil },
            tint: { _ in .orange },
            makeView: { model in
                guard let presentation = model.errorPresentation else { return nil }
                return AnyView(
                    NoticeCard(
                        title: presentation.title,
                        detail: presentation.detail,
                        symbol: "exclamationmark.triangle.fill",
                        tint: .orange,
                        autoDismissAfter: 8,
                        onDismiss: { model.errorText = nil }
                    )
                )
            }
        )
    ]
}

/// Swipeable activity widget carousel placed above `telemetryCard` and reused
/// verbatim by the `⌃⌘W` widgets-only popover.
struct ActivityWidgetPanel: View {
    @Bindable var model: AppModel
    let focus: WidgetFocusState
    var showsEmptyState = false
    let hostWindow: () -> NSWindow?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activeIndex: Int = 0
    @State private var dragOffset: CGFloat = 0
    @State private var isDragging: Bool = false
    @State private var viewportWidth: CGFloat = 332
    @State private var measuredHeights: [String: CGFloat] = [:]
    @State private var hitBox = WeakHitViewBox()
    @State private var scrollMonitor: Any?
    @State private var settleWork: DispatchWorkItem?
    @State private var lastScrollTime: TimeInterval = 0
    @State private var scrollVelocity: CGFloat = 0
    @State private var isHorizontalLocked: Bool = false
    @State private var hasLockedAxis: Bool = false

    private static let commitDistance: CGFloat = 54
    private static let commitVelocity: CGFloat = 220
    private static let edgeDamping: CGFloat = 0.25
    private static let settleSpring = Animation.spring(response: 0.30, dampingFraction: 0.84)

    private var activeEntries: [(widget: ActivityWidget, view: AnyView)] {
        ActivityWidget.all.compactMap { widget in
            guard let view = widget.makeView(model) else { return nil }
            return (widget, view)
        }
    }

    private var activeIDs: [String] {
        ActivityWidget.activeIDs(in: model)
    }

    private func normalizedProgress(count: Int) -> CGFloat {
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

    private func applyRequestedFocus(_ requested: String?) {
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
    private func carouselViewport(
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

    private func startScrollMonitor() {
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

    private func stopScrollMonitor() {
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            self.scrollMonitor = nil
        }
        cancelSettle()
    }

    private func scheduleSettle(count: Int) {
        cancelSettle()
        let work = DispatchWorkItem {
            finishSwipe(count: count)
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    private func cancelSettle() {
        settleWork?.cancel()
        settleWork = nil
    }

    private func finishSwipe(count: Int) {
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

    private func commitIndex(_ target: Int, count: Int) {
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

/// Compact 2.5pt elastic sliver indicator living inside the gap under the widget.
private struct ElasticSliverIndicator: View {
    let count: Int
    let progress: CGFloat
    let tint: Color
    let isDragging: Bool
    let onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let trackWidth: CGFloat = 44
    private static let trackHeight: CGFloat = 2.5

    var body: some View {
        let clamped = min(CGFloat(max(0, count - 1)), max(0, progress))
        let frac = clamped - floor(clamped)
        let midPeak = reduceMotion ? 0 : sin(frac * .pi)
        let baseWidth = max(14, Self.trackWidth / CGFloat(max(1, count)))
        let thumbWidth = min(Self.trackWidth, baseWidth + midPeak * 12)
        let travel = max(0, Self.trackWidth - thumbWidth)
        let ratio = count > 1 ? clamped / CGFloat(count - 1) : 0
        let leftOffset = ratio * travel

        Button(action: onTap) {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.10))
                    .frame(width: Self.trackWidth, height: Self.trackHeight)

                thumb(width: thumbWidth)
                    .offset(x: leftOffset)
            }
            .frame(width: Self.trackWidth + 16, height: 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Switch active widget")
        .accessibilityLabel("Switch active widget")
        .accessibilityValue("\(Int(clamped.rounded()) + 1) of \(count)")
        .animation(
            isDragging ? nil : (reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.30, dampingFraction: 0.84)),
            value: clamped
        )
    }

    @ViewBuilder
    private func thumb(width: CGFloat) -> some View {
        let shape = Capsule()
        let base = shape
            .fill(tint)
            .frame(width: width, height: Self.trackHeight)
        if #available(macOS 26.0, *) {
            base
                .glassEffect(.regular.tint(tint), in: shape)
                .shadow(color: tint.opacity(0.45), radius: 3, y: 0)
        } else {
            base
                .shadow(color: tint.opacity(0.55), radius: 3, y: 0)
        }
    }
}

// MARK: - Widget Primitives

/// Shared neutral card surface + optional radial glow for top activity widgets.
private extension View {
    func widgetCardSurface(tint: Color? = nil, cornerRadius: CGFloat = 14) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background {
                ZStack {
                    Color.primary.opacity(0.04)
                    if let tint {
                        SurfaceRadialGlow(color: tint, isActive: true)
                    }
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
    }

    /// Standard padded widget row shell matching `MediaWidgetView`.
    func widgetCardRow(tint: Color) -> some View {
        self
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .widgetCardSurface(tint: tint)
    }

    /// Hover-paused auto-dismiss TTL shared by completion and error widgets.
    func autoDismiss(after delay: TimeInterval?, key: AnyHashable, onDismiss: (() -> Void)?) -> some View {
        modifier(AutoDismissModifier(delay: delay, key: key, onDismiss: onDismiss))
    }
}

private struct AutoDismissModifier: ViewModifier {
    let delay: TimeInterval?
    let key: AnyHashable
    let onDismiss: (() -> Void)?
    @State private var isHovered = false

    private struct TaskKey: Equatable {
        let key: AnyHashable
        let isHovered: Bool
        let delay: TimeInterval?
    }

    func body(content: Content) -> some View {
        content
            .onHover { isHovered = $0 }
            .task(id: TaskKey(key: key, isHovered: isHovered, delay: delay)) {
                guard let delay, !isHovered, let onDismiss else { return }
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                onDismiss()
            }
    }
}

/// 42×42 tinted rounded-square icon, avatar, or spinner well matching `MediaWidgetView`.
private struct WidgetIconWell: View {
    let tint: Color
    var symbol: String?
    var image: NSImage?
    var showsSpinner = false

    var body: some View {
        let wellShape = RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .clipShape(wellShape)
                    .overlay(wellShape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
            } else {
                wellShape
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.28), tint.opacity(0.10)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(wellShape.strokeBorder(tint.opacity(0.30), lineWidth: 0.8))
                if showsSpinner {
                    ProgressView()
                        .controlSize(.small)
                        .tint(tint)
                } else if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(tint)
                }
            }
        }
        .frame(width: 42, height: 42)
        .shadow(color: .black.opacity(0.16), radius: 3, x: 0, y: 1.5)
    }
}

/// Circular tinted glass icon button used for compact widget actions.
private struct WidgetCircleButton: View {
    let systemImage: String
    let tint: Color
    let label: String
    var tintOpacity: Double = 0.42
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .contentShape(Circle())
                .liquidGlass(tint: tint, tintOpacity: tintOpacity, interactive: true, in: Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Shared widget card used by all notice widgets (`Caffeinate`, phone-app
/// updates, errors, and empty `.widgets` state) with hover-paused TTL.
private struct NoticeCard: View {
    let title: String
    let detail: String?
    var detailAccent: String?
    let symbol: String?
    let tint: Color
    var showsSpinner = false
    var action: (title: String, handler: () -> Void)?
    var autoDismissAfter: TimeInterval?
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            WidgetIconWell(tint: tint, symbol: symbol, showsSpinner: showsSpinner)

            VStack(alignment: .leading, spacing: 2.5) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                subtitleLine
            }

            Spacer(minLength: 6)

            trailingControl
        }
        .widgetCardRow(tint: tint)
        .autoDismiss(after: autoDismissAfter, key: "\(title)|\(detail ?? "")", onDismiss: onDismiss)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var subtitleLine: some View {
        if let detailAccent, let detail, !detail.isEmpty {
            HStack(spacing: 5) {
                Text(detailAccent)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(tint.opacity(0.92))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text("·")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } else if let detail, !detail.isEmpty {
            Text(detail)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var trailingControl: some View {
        if let action {
            Button(action.title, action: action.handler)
                .buttonStyle(NoticePillButtonStyle(tint: tint))
        } else if let onDismiss {
            WidgetCircleButton(
                systemImage: "xmark",
                tint: .secondary,
                label: "Dismiss notice",
                tintOpacity: 0.16,
                action: onDismiss
            )
        }
    }
}

private struct CaffeinateNoticeCard: View {
    let expiresAt: Date
    let onStop: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let remaining = max(1, Int(ceil(expiresAt.timeIntervalSince(context.date) / 60)))
            NoticeCard(
                title: "Display Awake",
                detail: "Screen stays on",
                detailAccent: "\(remaining)m left",
                symbol: "cup.and.saucer.fill",
                tint: .orange,
                action: ("Stop", onStop)
            )
        }
    }
}

/// Incoming or active phone call rendered with the shared widget primitives.
private struct CallWidgetCard: View {
    let call: PhoneCallState
    @Bindable var model: AppModel
    @State private var avatar: NSImage?

    private var isRinging: Bool { call.state == "ringing" }
    private var resolvedName: String? {
        let trimmed = call.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("Incoming Call") != .orderedSame else { return nil }
        return trimmed
    }
    private var displayTitle: String {
        resolvedName ?? call.number ?? (isRinging ? "Incoming call" : "Active call")
    }
    private var displaySubtitle: String {
        let phase = isRinging ? "Incoming call" : "Active call"
        if resolvedName != nil, let number = call.number, !number.isEmpty {
            return "\(phase) · \(number)"
        }
        return phase
    }

    var body: some View {
        HStack(spacing: 10) {
            callAvatar

            VStack(alignment: .leading, spacing: 2.5) {
                Text(displayTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(displaySubtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.green.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 6)

            HStack(spacing: 6) {
                if isRinging {
                    WidgetCircleButton(
                        systemImage: "phone.fill",
                        tint: .green,
                        label: "Answer call",
                        action: { model.respondToCall("accept") }
                    )
                }
                WidgetCircleButton(
                    systemImage: "phone.down.fill",
                    tint: .red,
                    label: isRinging ? "Decline call" : "End call",
                    action: { model.respondToCall("reject") }
                )
            }
        }
        .widgetCardRow(tint: .green)
        .task(id: call.contactHash) {
            guard let hash = call.contactHash, !hash.isEmpty else {
                avatar = nil
                return
            }
            avatar = await model.loadCallAvatar(hash: hash)
        }
    }

    @ViewBuilder
    private var callAvatar: some View {
        // Cached contact PNGs already have circular alpha; clip to Circle so no squircle shows behind them.
        Group {
            if let avatar {
                Image(nsImage: avatar)
                    .resizable()
                    .scaledToFill()
                    .clipShape(Circle())
            } else {
                let initials = callInitials(from: resolvedName ?? "")
                ZStack {
                    Circle().fill(Color.primary.opacity(0.12))
                    if initials.isEmpty {
                        Image(systemName: "person.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                    } else {
                        Text(initials)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                    }
                }
            }
        }
        .frame(width: 42, height: 42)
        .shadow(color: .black.opacity(0.16), radius: 3, x: 0, y: 1.5)
        .accessibilityHidden(true)
    }
}

/// Share/install transfer widget using the shared primitives + hover-paused TTL.
private struct TransferWidgetCard: View {
    let transfer: TransferState
    @Bindable var model: AppModel

    private var tint: Color {
        switch transfer.phase {
        case .succeeded: return .green
        case .failed: return .red
        default: return .accentColor
        }
    }

    private var symbol: String {
        switch transfer.phase {
        case .succeeded: return "checkmark"
        case .failed: return "exclamationmark.triangle.fill"
        case .awaitingAcceptance: return "tray.and.arrow.down.fill"
        default: return transfer.isFolder ? "folder.fill" : "doc.fill"
        }
    }

    private var subtitle: String {
        switch transfer.phase {
        case .progress:
            return transfer.totalBytes > 0 ? "\(transfer.percent)% · Transferring" : "Transferring…"
        case .installing:
            return "Installing on phone…"
        case .awaitingAcceptance:
            return "Incoming share"
        case .succeeded:
            return transfer.isIncoming ? "Saved to Downloads" : "Sent"
        case .failed(let message):
            return message.isEmpty ? "Transfer failed" : message
        }
    }

    private var autoDismissAfter: TimeInterval? {
        switch transfer.phase {
        case .succeeded: return transfer.installURL == nil ? 5 : 10
        case .failed: return 8
        default: return nil
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            WidgetIconWell(
                tint: tint,
                symbol: symbol,
                showsSpinner: transfer.phase == .installing
            )

            VStack(alignment: .leading, spacing: 2.5) {
                Text(transfer.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                if transfer.phase == .progress {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.10))
                            Capsule()
                                .fill(tint)
                                .frame(width: geo.size.width * min(1, max(0, transfer.fraction)))
                        }
                    }
                    .frame(height: 2.5)
                    .padding(.top, 1)
                }
            }

            Spacer(minLength: 6)

            trailingActions
        }
        .widgetCardRow(tint: tint)
        .autoDismiss(after: autoDismissAfter, key: "\(transfer.id)-\(subtitle)", onDismiss: {
            model.dismissTransfer()
        })
    }

    @ViewBuilder
    private var trailingActions: some View {
        switch transfer.phase {
        case .progress, .installing:
            WidgetCircleButton(
                systemImage: "xmark",
                tint: .secondary,
                label: "Cancel transfer",
                tintOpacity: 0.18,
                action: { Task { @MainActor in model.cancelTransfer() } }
            )
        case .awaitingAcceptance:
            HStack(spacing: 6) {
                Button("Accept") { Task { @MainActor in model.acceptPendingShares() } }
                    .buttonStyle(NoticePillButtonStyle(tint: .green))
                WidgetCircleButton(
                    systemImage: "xmark",
                    tint: .red,
                    label: "Reject share",
                    action: { Task { @MainActor in model.rejectPendingShares() } }
                )
            }
        case .succeeded:
            if transfer.installURL != nil {
                Button("Install") { Task { @MainActor in model.installSharedAPK() } }
                    .buttonStyle(NoticePillButtonStyle(tint: .green))
            } else if transfer.isIncoming {
                Button("Finder") { Task { @MainActor in model.revealTransferInFinder() } }
                    .buttonStyle(NoticePillButtonStyle(tint: .green))
            } else {
                WidgetCircleButton(
                    systemImage: "xmark",
                    tint: .secondary,
                    label: "Dismiss",
                    tintOpacity: 0.16,
                    action: { model.dismissTransfer() }
                )
            }
        case .failed:
            Button("Retry") { Task { @MainActor in model.retryTransfer() } }
                .buttonStyle(NoticePillButtonStyle(tint: .red))
        }
    }
}

private struct NoticePillButtonStyle: ButtonStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .contentShape(Capsule())
            .liquidGlass(tint: tint, tintOpacity: 0.45, interactive: true, in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.65), value: configuration.isPressed)
    }
}

private struct ActivitySlideHeightKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]

    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private final class WeakHitViewBox {
    weak var view: NSView?
}

private struct HitViewLocator: NSViewRepresentable {
    let onResolve: (NSView?) -> Void

    func makeNSView(context: Context) -> LocatorView {
        let view = LocatorView()
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: LocatorView, context: Context) {
        nsView.onResolve = onResolve
        onResolve(nsView)
    }

    final class LocatorView: NSView {
        var onResolve: ((NSView?) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onResolve?(self)
        }
    }
}
