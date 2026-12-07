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
    @Namespace var notifRowGlass

    /// The tab whose content is mounted. Lags `selectedTab` by one frame so the
    /// swap happens while the content is invisible.
    @State private var displayedTab: AppTab
    @State private var contentOpacity: Double = 1
    @State private var contentOffset: CGFloat = 0
    @State private var contentBlur: CGFloat = 0
    @State private var contentScale: CGFloat = 1
    @State private var isShadeExpanded = false
    @State private var shadeScrollMonitor: Any?
    @State private var shadeScrollDistance: CGFloat = 0
    @State private var shadeScrollResetWork: DispatchWorkItem?
    @State private var shadeRevealProgress: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    init(model: AppModel, screenHeight: CGFloat? = nil) {
        self.model = model
        self.screenHeight = screenHeight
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

            if model.selectedTab != .device || isShadeExpanded {
                AppTabBar(selection: $model.selectedTab, isConnected: model.isGattConnected)
                tabContent
                    .id(activeTab)
                    .opacity(contentOpacity)
                    .offset(y: contentOffset)
                    .blur(radius: contentBlur)
                    .scaleEffect(contentScale, anchor: .top)
                    .transition(
                        .asymmetric(
                            insertion: .opacity
                                .combined(with: .move(edge: .bottom))
                                .combined(with: .scale(scale: 0.985, anchor: .top)),
                            removal: .opacity
                                .combined(with: .move(edge: .bottom))
                                .combined(with: .scale(scale: 0.985, anchor: .top))
                        )
                    )
            } else {
                compactShadePreview
                    .transition(
                        .asymmetric(
                            insertion: .opacity
                                .combined(with: .move(edge: .top))
                                .combined(with: .scale(scale: 0.985, anchor: .bottom)),
                            removal: .opacity
                                .combined(with: .move(edge: .bottom))
                                .combined(with: .scale(scale: 0.985, anchor: .bottom))
                        )
                    )
            }

            if model.phoneUpdateState != .idle {
                PhoneUpdateTaskBanner(model: model)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86), value: isShadeExpanded)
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
            guard event.window != nil, model.selectedTab == .device else { return event }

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

    private var compactShadePreview: some View {
        VStack(spacing: 7) {
            AppTabBar(selection: $model.selectedTab, isConnected: model.isGattConnected)
                .padding(.bottom, 2)

            if activeTab == .device {
                VStack(spacing: 10) {
                    telemetryCard
                    DeviceStorageCard(model: model)
                        .frame(height: 42, alignment: .top)
                        .clipped()
                        .blur(radius: reduceMotion ? 0 : 1.8)
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .black, location: 0),
                                    .init(color: .black.opacity(0.72), location: 0.34),
                                    .init(color: .clear, location: 1),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                }
            } else {
                tabContent
                    .id(activeTab)
                    .frame(height: 118, alignment: .top)
                    .clipped()
                    .mask(
                        VStack(spacing: 0) {
                            Rectangle()
                                .fill(Color.black)
                                .frame(height: 64)
                            Rectangle()
                                .fill(
                                    LinearGradient(
                                        colors: [.black, .black.opacity(0.62), .clear],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                                .frame(height: 54)
                        }
                    )
                    .blur(radius: reduceMotion ? 0 : 1.4)
            }
        }
        .overlay(alignment: .bottom) {
            Capsule()
                .fill(Color.primary.opacity(0.28))
                .frame(width: 34, height: 4)
                .padding(.bottom, 2)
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
