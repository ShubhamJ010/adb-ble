import AppKit
import Observation
import SwiftUI

/// Popover menu bar UI: header, tab bar, tab content.
struct MenuBarView: View {
    @Bindable var model: AppModel
    let screenHeight: CGFloat?
    @State var swipe = SwipeRefreshGate()
    @State var isOverAlertsHistory = false
    @State var alertsHistoryScroll: NSScrollView?
    /// One-shot highlight on the auto-sync lane when a clip arrives.
    @State var syncFlash = false
    /// Bumps on every stream-button tap so the symbol morphs even in web
    /// mode, where a tap changes no state (and nothing toggles).
    @State var streamTapCount = 0
    @Namespace var notifRowGlass
    let shadeState: ShadeAnimationState
    /// Opens the floating scrcpy mirror window. Nil in snapshot builds.
    /// The package selects single-app mode; nil opens classic full mirror.
    let onMirror: ((String?) -> Void)?
    /// Opens the same Spotlight clipboard panel as `⌃⌘V`. Nil in snapshot builds.
    let onClipboardHistory: (() -> Void)?
    /// Reports the desired popover height and the full expanded content height.
    let onHeightChange: ((CGFloat, CGFloat) -> Void)?

    /// The tab whose content is mounted. Lags `selectedTab` by one frame so the
    /// swap happens while the content is invisible.
    @State private var displayedTab: AppTab
    @State private var contentOpacity: Double = 1
    @State private var contentOffset: CGFloat = 0
    @State private var contentBlur: CGFloat = 0
    @State private var contentScale: CGFloat = 1
    @State private var shadeSnapTimer: Timer?
    @State private var shadeSnapStartProgress: CGFloat = 0
    @State private var shadeSnapTargetProgress: CGFloat = 0
    @State private var shadeSnapStartTime: TimeInterval = 0
    @State private var shadeSnapDuration: TimeInterval = 0.34
    @State private var hostWindowBox = WeakWindowBox()
    @State private var shadeScrollMonitor: Any?
    @State private var shadeSettleWork: DispatchWorkItem?
    @State private var lastShadeScrollTime: TimeInterval = 0
    @State private var shadeScrollVelocity: CGFloat = 0
    @State private var shadeSnapEaseOut = false
    @State private var didHapticFullOpen = false
    @State private var didHapticFullClose = true
    @State private var didHapticDetent = false
    @State private var isShadeDragging = false
    @State private var clipCardTop: CGFloat?
    @State private var shadeTopY: CGFloat = 0
    @State private var expandedRootHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    init(
        model: AppModel,
        screenHeight: CGFloat? = nil,
        shadeState: ShadeAnimationState = ShadeAnimationState(),
        onMirror: ((String?) -> Void)? = nil,
        onClipboardHistory: (() -> Void)? = nil,
        onHeightChange: ((CGFloat, CGFloat) -> Void)? = nil
    ) {
        self.model = model
        self.screenHeight = screenHeight
        self.shadeState = shadeState
        self.onMirror = onMirror
        self.onClipboardHistory = onClipboardHistory
        self.onHeightChange = onHeightChange
        let initialTab: AppTab = (model.isGattConnected || model.selectedTab == .settings)
            ? model.selectedTab
            : .device
        _displayedTab = State(initialValue: initialTab)
    }

    private var activeTab: AppTab { displayedTab }

    private var isDeviceShadePresented: Bool {
        !model.setup.isPresented && activeTab == .device
    }

    private var shadeCollapsedHeight: CGFloat {
        guard shadeTopY > 0, let clipCardTop, clipCardTop > 0 else { return 0 }
        return shadeTopY + clipCardTop + 47
    }

    /// Keep the wizard inside the display, leaving room for the header and rail.
    private var setupContentHeight: CGFloat {
        min(372, max(220, (screenHeight ?? 900) - 260))
    }

    var body: some View {
        Group {
            if model.setup.isPresented {
                SetupFlowView(
                    setup: model.setup,
                    link: SetupLinkStatus(
                        bluetoothOn: model.bluetoothOK,
                        gattConnected: model.isGattConnected,
                        reconnecting: model.smartLinkPhase == .reconnecting,
                        adbReady: model.isAdbConnected,
                        shizukuReady: model.phonePermissions["shizuku"],
                        endpoint: model.endpoint,
                        phoneName: model.deviceName
                    ),
                    error: model.errorPresentation,
                    onEnableADB: { model.enableAdb() },
                    onReconnectLink: { model.forceReconnectSmartLink() },
                    maxContentHeight: setupContentHeight
                )
                .transition(.opacity)
            } else {
                menuContent
            }
        }
        .padding(14)
        .frame(width: 360)
        .coordinateSpace(name: "menuRoot")
        .fixedSize(horizontal: false, vertical: true)
        .background(.ultraThinMaterial)
        .background(
            HostWindowLocator { window in
                hostWindowBox.window = window
            }
        )
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: MenuBarRootHeightKey.self, value: proxy.size.height)
            }
        )
        .onPreferenceChange(MenuBarRootHeightKey.self) { height in
            guard height > 0 else { return }
            if isDeviceShadePresented {
                guard abs(height - expandedRootHeight) > 0.5 else { return }
                expandedRootHeight = height
                scheduleShadeHeightReport()
            } else {
                shadeState.isVisible = false
                DispatchQueue.main.async {
                    onHeightChange?(height, height)
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.setup.isPresented)
        .onAppear {
            startSwipeMonitor()
            startShadeScrollMonitor()
            Task { @MainActor in
                model.setup.startIfNeeded()
                model.setup.resumeScanIfNeeded()
            }
        }
        .onDisappear {
            stopSwipeMonitor()
            stopShadeScrollMonitor()
        }
    }

    private var menuContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            AppTabBar(selection: $model.selectedTab, isConnected: model.isGattConnected)

            if activeTab == .device {
                deviceShadeContent
                    .opacity(contentOpacity)
                    .offset(y: contentOffset)
                    .blur(radius: contentBlur)
                    .scaleEffect(contentScale, anchor: .top)
            } else {
                tabContent
                    .id(activeTab)
                    .opacity(contentOpacity)
                    .offset(y: contentOffset)
                    .blur(radius: contentBlur)
                    .scaleEffect(contentScale, anchor: .top)
            }

            if let expiresAt = model.caffeinateExpiresAt {
                CaffeinateActiveBanner(expiresAt: expiresAt) {
                    model.stopCaffeinate(reason: "user stop")
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            AppNoticeBanner(model: model)
        }
        .onChange(of: model.selectedTab) { _, newTab in
            if newTab != .device {
                cancelShadeSnap()
                cancelShadeSettle()
                didHapticFullOpen = false
                didHapticFullClose = true
                didHapticDetent = false
                isShadeDragging = false
                shadeState.progress = 0
                shadeState.isVisible = false
            }
            guard newTab != displayedTab else { return }
            var snap = Transaction()
            snap.disablesAnimations = true
            withTransaction(snap) {
                contentOpacity = 0
                contentOffset = reduceMotion ? 0 : 7
                contentBlur = reduceMotion ? 0 : 4
                contentScale = reduceMotion ? 1 : 0.985
                displayedTab = newTab
            }
            DispatchQueue.main.async {
                guard model.selectedTab == newTab else { return }
                if reduceMotion {
                    contentOpacity = 1
                } else {
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.9)) {
                        contentOpacity = 1
                        contentOffset = 0
                        contentBlur = 0
                        contentScale = 1
                    }
                }
            }
        }
    }

    private func startShadeScrollMonitor() {
        guard shadeScrollMonitor == nil else { return }
        shadeScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard let hostWindow = hostWindowBox.window,
                  event.window === hostWindow,
                  isDeviceShadePresented else { return event }

            if !event.momentumPhase.isEmpty {
                return event
            }

            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                isShadeDragging = false
                finishShadeSwipe()
                return event
            }

            let verticalDelta = event.scrollingDeltaY
            guard abs(verticalDelta) > abs(event.scrollingDeltaX), verticalDelta != 0 else {
                if event.phase.isEmpty { scheduleShadeSettle() }
                return event
            }

            guard shadeCollapsedHeight > 0, expandedRootHeight > shadeCollapsedHeight else {
                return event
            }

            cancelShadeSnap()
            cancelShadeSettle()

            if event.phase.contains(.began) {
                lastShadeScrollTime = 0
                shadeScrollVelocity = 0
                didHapticDetent = false
                isShadeDragging = true
            }

            // Natural trackpad scrolling reports a finger-down gesture as a
            // positive precise delta; mouse wheels use the opposite sign.
            let scrollingDown = event.hasPreciseScrollingDeltas
                ? verticalDelta > 0
                : verticalDelta < 0
            let scaledDelta = abs(verticalDelta) * (event.hasPreciseScrollingDeltas ? 1 : 20)
            let signedDelta = scrollingDown ? scaledDelta : -scaledDelta
            let now = ProcessInfo.processInfo.systemUptime
            if lastShadeScrollTime > 0 {
                let dt = max(0.008, now - lastShadeScrollTime)
                let instantVelocity = signedDelta / dt
                shadeScrollVelocity = shadeScrollVelocity * 0.35 + instantVelocity * 0.65
            } else {
                shadeScrollVelocity = signedDelta / 0.016
            }
            lastShadeScrollTime = now

            let deltaProgress = signedDelta / shadeSwipeDistance
            setShadeProgress(shadeState.progress + deltaProgress)

            if event.phase.isEmpty {
                scheduleShadeSettle()
            }
            return event
        }
    }

    private func stopShadeScrollMonitor() {
        if let shadeScrollMonitor {
            NSEvent.removeMonitor(shadeScrollMonitor)
            self.shadeScrollMonitor = nil
        }
        cancelShadeSettle()
        cancelShadeSnap()
    }

    private var shadeSwipeDistance: CGFloat { 240 }
    private var shadeFlickVelocityThreshold: CGFloat { 550 }

    private func scheduleShadeSettle() {
        cancelShadeSettle()
        let work = DispatchWorkItem {
            guard isDeviceShadePresented else { return }
            finishShadeSwipe()
        }
        shadeSettleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    private func cancelShadeSettle() {
        shadeSettleWork?.cancel()
        shadeSettleWork = nil
    }

    private func finishShadeSwipe() {
        let velocity = shadeScrollVelocity
        lastShadeScrollTime = 0
        shadeScrollVelocity = 0
        isShadeDragging = false

        if abs(velocity) >= shadeFlickVelocityThreshold {
            let target: CGFloat = velocity > 0 ? 1 : 0
            let speedFactor = min(1, (abs(velocity) - shadeFlickVelocityThreshold) / 1400)
            let duration = 0.28 - 0.08 * speedFactor
            if abs(target - shadeState.progress) > 0.04 {
                haptic(.levelChange)
            }
            animateShade(to: target, duration: duration, easeOut: true)
        } else {
            let target: CGFloat = shadeState.progress >= 0.45 ? 1 : 0
            animateShade(to: target, duration: 0.34, easeOut: false)
        }
    }

    private func animateShade(to target: CGFloat, duration: TimeInterval = 0.34, easeOut: Bool = false) {
        cancelShadeSnap()
        let start = shadeState.progress
        let clampedTarget = min(1, max(0, target))
        guard abs(clampedTarget - start) > 0.001 else {
            setShadeProgress(clampedTarget)
            return
        }
        guard !reduceMotion else {
            setShadeProgress(clampedTarget)
            return
        }
        shadeSnapStartProgress = start
        shadeSnapTargetProgress = clampedTarget
        shadeSnapStartTime = ProcessInfo.processInfo.systemUptime
        shadeSnapDuration = duration
        shadeSnapEaseOut = easeOut
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { timer in
            let elapsed = ProcessInfo.processInfo.systemUptime - shadeSnapStartTime
            let t = min(1, max(0, elapsed / shadeSnapDuration))
            let eased: CGFloat
            if shadeSnapEaseOut {
                eased = 1 - pow(1 - t, 3)
            } else {
                eased = t < 0.5
                    ? 4 * t * t * t
                    : 1 - pow(-2 * t + 2, 3) / 2
            }
            let progress = shadeSnapStartProgress
                + (shadeSnapTargetProgress - shadeSnapStartProgress) * eased
            setShadeProgress(progress)
            if t >= 1 {
                timer.invalidate()
                shadeSnapTimer = nil
                setShadeProgress(shadeSnapTargetProgress)
            }
        }
        shadeSnapTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelShadeSnap() {
        shadeSnapTimer?.invalidate()
        shadeSnapTimer = nil
    }

    private func setShadeProgress(_ progress: CGFloat) {
        let clamped = min(1, max(0, progress))
        if clamped >= 0.999 {
            if !didHapticFullOpen {
                didHapticFullOpen = true
                haptic(.alignment)
            }
        } else if clamped < 0.96 {
            didHapticFullOpen = false
        }

        if clamped <= 0.001 {
            if !didHapticFullClose {
                didHapticFullClose = true
                haptic(.levelChange)
            }
        } else if clamped > 0.04 {
            didHapticFullClose = false
        }

        // Tactile commit detent during slow drags crossing the 45% threshold.
        if isShadeDragging {
            if clamped >= 0.45 && !didHapticDetent {
                didHapticDetent = true
                haptic(.generic)
            } else if clamped < 0.40 && didHapticDetent {
                didHapticDetent = false
            }
        }

        shadeState.progress = clamped
        reportShadeHeight(at: clamped)
    }

    private func reportShadeHeight(at progress: CGFloat) {
        let collapsed = shadeCollapsedHeight
        let expanded = expandedRootHeight
        let canExpand = isDeviceShadePresented && collapsed > 0 && expanded > collapsed
        if shadeState.isVisible != canExpand {
            shadeState.isVisible = canExpand
        }
        guard canExpand else { return }
        let height = collapsed + (expanded - collapsed) * min(1, max(0, progress))
        onHeightChange?(height, expanded)
    }

    private func scheduleShadeHeightReport() {
        DispatchQueue.main.async {
            guard isDeviceShadePresented else { return }
            reportShadeHeight(at: shadeState.progress)
        }
    }

    private var deviceShadeContent: some View {
        deviceShadeStack
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .preference(key: DeviceShadeTopKey.self, value: proxy.frame(in: .named("menuRoot")).minY)
                }
            )
            .fixedSize(horizontal: false, vertical: true)
            .coordinateSpace(name: "deviceShade")
            .onPreferenceChange(DeviceClipTopKey.self) { value in
                guard clipCardTop == nil || abs(value - (clipCardTop ?? 0)) > 0.5 else { return }
                clipCardTop = value
                scheduleShadeHeightReport()
            }
            .onPreferenceChange(DeviceShadeTopKey.self) { value in
                guard abs(value - shadeTopY) > 0.5 else { return }
                shadeTopY = value
                scheduleShadeHeightReport()
            }
    }

    private var deviceShadeStack: some View {
        VStack(spacing: 10) {
            telemetryCard
            deviceClipboardCard
            DeviceStorageCard(model: model)
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private struct DeviceShadeTopKey: PreferenceKey {
        static let defaultValue: CGFloat = 0

        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
            value = max(value, nextValue())
        }
    }

    private struct MenuBarRootHeightKey: PreferenceKey {
        static let defaultValue: CGFloat = 0

        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
            value = max(value, nextValue())
        }
    }

    // MARK: - Header

    var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(model.deviceName ?? "ADB BLE")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white.opacity(0.96))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            HeaderStatusControls(model: model)
        }
    }

    // MARK: - Tabs

    @ViewBuilder
    var tabContent: some View {
        switch activeTab {
        case .device:
            deviceTab
        case .alerts:
            AlertsTabView(
                model: model,
                swipe: swipe,
                isOverHistory: $isOverAlertsHistory,
                historyScroll: $alertsHistoryScroll
            )
        case .settings:
            settingsTab
        }
    }
}

private struct CaffeinateActiveBanner: View {
    let expiresAt: Date
    let onStop: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let remaining = max(1, Int(ceil(expiresAt.timeIntervalSince(context.date) / 60)))
            HStack(spacing: 8) {
                Image(systemName: "cup.and.saucer.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.orange)

                Text("Display Awake · \(remaining)m")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer()

                Button("Stop", action: onStop)
                    .buttonStyle(FlowActionButtonStyle(tint: .orange))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.orange.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.8)
            )
        }
    }
}

private final class WeakWindowBox {
    weak var window: NSWindow?
}

private struct HostWindowLocator: NSViewRepresentable {
    let onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> LocatorView {
        let view = LocatorView()
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: LocatorView, context: Context) {
        nsView.onResolve = onResolve
        onResolve(nsView.window)
    }

    final class LocatorView: NSView {
        var onResolve: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onResolve?(window)
        }
    }
}
