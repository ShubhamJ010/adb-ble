import AppKit
import Observation
import SwiftUI

/// Popover menu bar UI: header, tab bar, tab content.
struct MenuBarView: View {
    @Bindable var model: AppModel
    let screenHeight: CGFloat?
    @State var swipe = SwipeRefreshGate()
    @State var isOverHistory = false
    @State var historyScroll: NSScrollView?
    @State var isOverAlertsHistory = false
    @State var alertsHistoryScroll: NSScrollView?
    /// One-shot highlight on the auto-sync lane when a clip arrives.
    @State var syncFlash = false
    /// Bumps on every stream-button tap so the symbol morphs even in web
    /// mode, where a tap changes no state (and nothing toggles).
    @State var streamTapCount = 0
    @Namespace var notifRowGlass
    /// Opens the floating scrcpy mirror window. Nil in snapshot builds.
    /// The package selects single-app mode; nil opens classic full mirror.
    let onMirror: ((String?) -> Void)?

    /// The tab whose content is mounted. Lags `selectedTab` by one frame so the
    /// swap happens while the content is invisible.
    @State private var displayedTab: AppTab
    @State private var contentOpacity: Double = 1
    @State private var contentOffset: CGFloat = 0
    @State private var contentBlur: CGFloat = 0
    @State private var contentScale: CGFloat = 1
    @State private var isShadeExpanded = false
    @State private var hostWindowBox = WeakWindowBox()
    @State private var shadeScrollMonitor: Any?
    @State private var shadeScrollDistance: CGFloat = 0
    @State private var shadeScrollResetWork: DispatchWorkItem?
    @State private var shadeRevealProgress: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    init(model: AppModel, screenHeight: CGFloat? = nil, onMirror: ((String?) -> Void)? = nil) {
        self.model = model
        self.screenHeight = screenHeight
        self.onMirror = onMirror
        let initialTab: AppTab = (model.isGattConnected || model.selectedTab == .settings)
            ? model.selectedTab
            : .device
        _displayedTab = State(initialValue: initialTab)
    }

    private var activeTab: AppTab { displayedTab }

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
        .background(.ultraThinMaterial)
        .background(
            HostWindowLocator { window in
                hostWindowBox.window = window
            }
        )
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
            if newTab != .device, isShadeExpanded {
                withAnimation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86)) {
                    isShadeExpanded = false
                    shadeRevealProgress = 0
                }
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
                  model.selectedTab == .device else { return event }

            if !event.momentumPhase.isEmpty {
                if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                    resetShadeScroll()
                }
                return event
            }

            if event.phase == .mayBegin || event.phase == .began {
                resetShadeScroll()
            }

            let verticalDelta = event.scrollingDeltaY
            guard abs(verticalDelta) > abs(event.scrollingDeltaX), verticalDelta != 0 else {
                if event.phase.isEmpty { scheduleShadeScrollReset() }
                return event
            }

            // Natural trackpad scrolling reports a finger-down gesture as a
            // positive precise delta; mouse wheels use the opposite sign.
            let scrollingDown = event.hasPreciseScrollingDeltas
                ? verticalDelta > 0
                : verticalDelta < 0
            if scrollingDown {
                shadeScrollDistance += abs(verticalDelta) * (event.hasPreciseScrollingDeltas ? 1 : 12)
                if shadeScrollDistance >= 28 {
                    if isShadeExpanded {
                        resetShadeScroll()
                    } else {
                        expandShade()
                    }
                } else if event.phase.isEmpty {
                    scheduleShadeScrollReset()
                }
            } else {
                if isShadeExpanded {
                    shadeScrollDistance += abs(verticalDelta) * (event.hasPreciseScrollingDeltas ? 1 : 12)
                    if shadeScrollDistance >= 28 {
                        collapseShade()
                    } else if event.phase.isEmpty {
                        scheduleShadeScrollReset()
                    }
                } else {
                    resetShadeScroll()
                }
            }

            if event.phase == .ended || event.phase == .cancelled {
                if shadeScrollDistance >= 18, !isShadeExpanded {
                    expandShade()
                } else if shadeScrollDistance >= 18, isShadeExpanded {
                    collapseShade()
                } else {
                    resetShadeScroll()
                }
            }
            return event
        }
    }

    private func stopShadeScrollMonitor() {
        if let shadeScrollMonitor {
            NSEvent.removeMonitor(shadeScrollMonitor)
            self.shadeScrollMonitor = nil
        }
        resetShadeScroll()
    }

    private func scheduleShadeScrollReset() {
        shadeScrollResetWork?.cancel()
        let reset = DispatchWorkItem {
            resetShadeScroll()
        }
        shadeScrollResetWork = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: reset)
    }

    private func resetShadeScroll() {
        shadeScrollResetWork?.cancel()
        shadeScrollResetWork = nil
        shadeScrollDistance = 0
    }

    private func expandShade() {
        resetShadeScroll()
        haptic(.alignment)
        withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.82)) {
            isShadeExpanded = true
            shadeRevealProgress = 1
        }
    }

    private func collapseShade() {
        resetShadeScroll()
        haptic(.levelChange)
        withAnimation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86)) {
            isShadeExpanded = false
            shadeRevealProgress = 0
        }
    }

    private var deviceShadeContent: some View {
        VStack(spacing: 10) {
            telemetryCard
            DeviceStorageCard(model: model)
                .frame(maxHeight: isShadeExpanded ? nil : 42, alignment: .top)
                .clipped()
                .blur(radius: (isShadeExpanded || reduceMotion) ? 0 : 1.8)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black.opacity(isShadeExpanded ? 1 : 0.72), location: 0.34),
                            .init(color: .black.opacity(isShadeExpanded ? 1 : 0), location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
        }
        .overlay(alignment: .bottom) {
            if !isShadeExpanded {
                Capsule()
                    .fill(Color.primary.opacity(0.28))
                    .frame(width: 34, height: 4)
                    .padding(.bottom, 2)
                    .transition(.opacity)
            }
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
        case .clipboard:
            clipboardTab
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
