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

    /// The tab whose content is mounted. Lags `selectedTab` by one frame so the
    /// swap happens while the content is invisible.
    @State private var displayedTab: AppTab
    @State private var contentOpacity: Double = 1
    @State private var contentOffset: CGFloat = 0
    @State private var contentBlur: CGFloat = 0
    @State private var contentScale: CGFloat = 1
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
        .animation(.easeOut(duration: 0.2), value: model.setup.isPresented)
        .onAppear {
            startSwipeMonitor()
            Task { @MainActor in
                model.setup.startIfNeeded()
                model.setup.resumeScanIfNeeded()
            }
        }
        .onDisappear { stopSwipeMonitor() }
    }

    private var menuContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            AppTabBar(selection: $model.selectedTab, isConnected: model.isGattConnected)
            tabContent
                .id(activeTab)
                .opacity(contentOpacity)
                .offset(y: contentOffset)
                .blur(radius: contentBlur)
                .scaleEffect(contentScale, anchor: .top)
                // AppKit animates the popover's size change. Animating layout
                // here would run a second clock against it and stutter, so only
                // drawing properties move.
                .onChange(of: model.selectedTab) { _, newTab in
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

    // MARK: - Shared smart-link wording

    @ViewBuilder
    func smartLinkStatusLabel(fontSize: CGFloat) -> some View {
        if model.smartLinkPhase == .reconnecting {
            TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
                Text(model.smartLinkText(at: ctx.date))
                    .font(.system(size: fontSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else {
            Text(model.smartLinkText)
                .font(.system(size: fontSize))
                .foregroundStyle(.secondary)
                .lineLimit(1)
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
