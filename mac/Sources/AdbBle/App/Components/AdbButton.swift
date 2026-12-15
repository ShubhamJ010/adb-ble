import SwiftUI

/// Compact 26x26 header button for ADB status & info popover.
struct AdbButton: View {
    @Bindable var model: AppModel
    @State private var showInfo = false

    private var iconColor: Color {
        if model.isAdbConnected { return .green }
        return .secondary.opacity(0.65)
    }

    private var helpText: String {
        if model.isAdbConnected, let ep = model.endpoint, ep.hasAdb {
            return "ADB connected · \(ep.address)"
        }
        return "ADB · \(model.adbState.statusSummary)"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button {
            showInfo.toggle()
        } label: {
            AdbIconShape()
                .fill(iconColor, style: FillStyle(eoFill: true))
                .frame(width: 16, height: 16)
            .frame(width: 26, height: 26)
            .contentShape(shape)
            .liquidGlass(
                tint: iconColor,
                tintOpacity: model.isAdbConnected ? 0.34 : 0.16,
                interactive: true,
                in: shape
            )
            .animation(.spring(response: 0.36, dampingFraction: 0.74), value: model.isAdbConnected)
        }
        .buttonStyle(.plain)
        .help(helpText)
        .popover(isPresented: $showInfo, arrowEdge: .bottom) {
            infoPopover
        }
        .onChange(of: showInfo) { _, isShown in
            guard isShown, !model.isAdbConnected else { return }
            Task { @MainActor in
                _ = await model.syncExternalAdbConnection(startDaemonIfNeeded: false)
            }
        }
    }

    private var infoPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("ADB")
                    .font(.system(size: 13, weight: .bold))
                HStack(alignment: .top, spacing: 5) {
                    Text(subtitleText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let shizukuPortHelp {
                        HelpTooltip(
                            tooltip: shizukuPortHelp,
                            title: "Port unavailable without Shizuku",
                            tint: .red
                        )
                    }
                }
            }

            if let presentation = model.errorPresentation {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 11, weight: .semibold))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(presentation.title)
                            .font(.system(size: 11, weight: .semibold))
                        Text(presentation.detail)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
            }

            VStack(alignment: .leading, spacing: 7) {
                infoRow(label: "Address", value: addressText)
                infoRow(label: "Transport", value: transportText)
                infoRow(label: "State", value: stateText, valueColor: model.isAdbConnected ? .green : .primary)
            }

            Divider().opacity(0.4)

            actionRow
        }
        .padding(12)
        .frame(width: 220)
    }

    private var shizukuPortHelp: String? {
        switch model.adbState {
        case .noShizukuApp:
            return "No Shizuku-compatible service is active. Install and start Shizuku, or start Sui, then authorize AdbBle."
        case .shizukuStopped:
            return "Start Shizuku on the phone, then refresh ADB state. Shizuku must stay running to fetch the wireless ADB port."
        case .shizukuNoPermission:
            return "Allow AdbBle in Shizuku on the phone, then refresh ADB state."
        default:
            return nil
        }
    }

    private var subtitleText: String {
        if model.isAdbConnected {
            return "Connected over the wireless network."
        }
        if !model.isGattConnected && model.usableCachedAdbEndpoint != nil {
            return "Cached endpoint ready — connects over Wi-Fi, no Bluetooth needed."
        }
        if !model.isGattConnected && model.adbState == .unknown {
            return "Connect phone over Bluetooth first."
        }
        return model.adbState.statusSummary
    }

    private var addressText: String {
        if let ip = model.endpoint?.ip, !ip.isEmpty, ip != "0.0.0.0" {
            return ip
        }
        return "—"
    }

    private var transportText: String {
        if let ep = model.endpoint, ep.hasAdb { return ep.address }
        if let cached = model.usableCachedAdbEndpoint { return "\(cached.address) (cached)" }
        return "—"
    }

    private var stateText: String {
        if model.isAdbConnected { return "Device connected" }
        if model.isAdbFetching { return "Fetching port…" }
        if model.isAdbConnecting { return "Connecting…" }
        if model.isAdbHeldForScreenOn { return "Waiting for phone screen" }
        if model.endpoint?.hasAdb == true { return "Port ready" }
        if model.usableCachedAdbEndpoint != nil { return "Cached port ready" }
        if case .active = model.adbState { return "Listening" }
        if case .ready = model.adbState { return "Ready" }
        return "Disconnected"
    }

    private func infoRow(label: String, value: String, valueColor: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        let action = model.adbNextAction
        if model.isAdbConnected {
            Button {
                model.performAdbNextAction()
                showInfo = false
            } label: {
                Text(action.title)
            }
            .buttonStyle(FlowActionButtonStyle(
                tint: actionTint(action),
                isLoading: action.isBusy
            ))
            .frame(maxWidth: .infinity)
            .disabled(action.isBusy)
        } else {
            HStack(spacing: 6) {
                Button {
                    model.performAdbNextAction()
                } label: {
                    Text(action.title)
                }
                .buttonStyle(FlowActionButtonStyle(
                    tint: actionTint(action),
                    isLoading: action.isBusy
                ))
                .frame(maxWidth: .infinity)
                .disabled(action.isBusy)

                if action != .refresh && model.isGattConnected {
                    Button {
                        model.refreshAdb()
                    } label: {
                        if model.isAdbRefreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(FlowActionButtonStyle(tint: .secondary))
                    .frame(width: 28)
                    .disabled(action.isBusy || model.isAdbRefreshing)
                    .help("Refresh ADB state and check for an existing adb connection. This does not fetch a new port.")
                    .accessibilityLabel("Refresh ADB state")
                }
            }
        }
    }

    private func actionTint(_ action: AppModel.AdbNextAction) -> Color {
        switch action {
        case .disconnect: return .red
        case .scan, .cancelScan, .refresh: return .secondary
        case .fetchEndpoint, .connect, .waiting: return .accentColor
        }
    }
}

struct FlowActionButtonStyle: ButtonStyle {
    let tint: Color
    var isLoading = false
    var isLarge = false

    func makeBody(configuration: Configuration) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(tint.opacity(configuration.isPressed ? 0.78 : 0.92))

            if isLoading {
                LoadingSweep()
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            configuration.label
                .font(.system(size: isLarge ? 12 : 11, weight: .semibold))
                .foregroundStyle(.white)
                .zIndex(1)
        }
        .frame(height: isLarge ? 42 : 28)
        .scaleEffect(configuration.isPressed ? 0.975 : 1)
        .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(.white.opacity(configuration.isPressed ? 0.42 : 0.18))
        )
        .shadow(
            color: tint.opacity(configuration.isPressed ? 0.12 : 0.18),
            radius: configuration.isPressed ? 2 : 5,
            y: 2
        )
    }
}

private struct LoadingSweep: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isMoving = false

    var body: some View {
        GeometryReader { proxy in
            let sweepWidth = max(42, proxy.size.width * 0.36)
            Rectangle()
                .fill(
                    LinearGradient(
                        colors: [.clear, .white.opacity(0.48), .white.opacity(0.62), .white.opacity(0.48), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(width: sweepWidth)
                .offset(x: isMoving ? proxy.size.width : -sweepWidth)
                .animation(
                    reduceMotion ? nil : .linear(duration: 1.35).repeatForever(autoreverses: false),
                    value: isMoving
                )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            isMoving = !reduceMotion
        }
        .onChange(of: reduceMotion) { _, isReduced in
            isMoving = !isReduced
        }
    }
}
