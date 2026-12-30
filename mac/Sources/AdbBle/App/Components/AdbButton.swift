import SwiftUI

/// Compact 26x26 header button for ADB status and its paired-device popover.
struct AdbButton: View {
    let model: AppModel
    @Binding var isPopoverPresented: Bool
    var isExpanded: Bool = true
    var size: CGFloat = 26

    init(
        model: AppModel,
        isPopoverPresented: Binding<Bool> = .constant(false),
        isExpanded: Bool = true,
        size: CGFloat = 26
    ) {
        self.model = model
        self._isPopoverPresented = isPopoverPresented
        self.isExpanded = isExpanded
        self.size = size
    }

    private var iconColor: Color {
        if model.device.isAdbConnected { return .green }
        if model.settings.endpoint?.hasAdb == true || model.device.usableCachedAdbEndpoint != nil { return .accentColor }
        return .secondary.opacity(0.65)
    }

    private var statusSummary: String {
        if model.device.isAdbConnected { return "Connected" }
        if model.device.isAdbFetching { return "Fetching port…" }
        if model.device.isAdbConnecting { return "Connecting…" }
        if model.device.isAdbRefreshing { return "Refreshing…" }
        if model.device.isAdbHeldForScreenOn { return "Waiting for screen" }
        if model.settings.endpoint?.hasAdb == true { return "Port ready" }
        if model.device.usableCachedAdbEndpoint != nil { return "Cached port ready" }
        if !model.link.isGattConnected { return "No Bluetooth link" }
        return model.device.adbState.statusSummary
    }

    private var helpText: String {
        if model.device.isAdbConnected, let ep = model.settings.endpoint, ep.hasAdb {
            return "ADB connected · \(ep.address)"
        }
        return "ADB · \(statusSummary)"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: isExpanded ? 8 : size / 2, style: .continuous)
        Button {
            isPopoverPresented.toggle()
        } label: {
            ZStack {
                if isExpanded {
                    AdbIconShape()
                        .fill(iconColor, style: FillStyle(eoFill: true))
                        .frame(width: 16, height: 16)
                        .transition(.opacity)
                } else {
                    Circle()
                        .fill(iconColor.opacity(model.device.isAdbConnected || model.settings.endpoint?.hasAdb == true ? 0.92 : 0.45))
                        .overlay(
                            Circle().strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75)
                        )
                        .transition(.opacity)
                }
            }
            .frame(width: size, height: size)
            .contentShape(shape)
            .liquidGlass(
                tint: iconColor,
                tintOpacity: isExpanded ? (model.device.isAdbConnected ? 0.22 : 0.14) : 0.0,
                interactive: isExpanded,
                in: shape
            )
            .animation(.spring(response: 0.36, dampingFraction: 0.74), value: model.device.isAdbConnected)
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel("ADB")
        .accessibilityValue(statusSummary)
        .accessibilityHint("Opens ADB controls for the paired Bluetooth phone")
        .accessibilityHidden(!isExpanded)
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
            AdbDevicePopover(model: model) {
                isPopoverPresented = false
            }
        }
        .onChange(of: isPopoverPresented) { _, isShown in
            guard isShown, !model.device.isAdbConnected else { return }
            Task { @MainActor in
                _ = await model.device.syncExternalAdbConnection(startDaemonIfNeeded: false)
            }
        }
    }
}

/// Minimal ADB popover focused solely on the BLE-paired phone.
struct AdbDevicePopover: View {
    let model: AppModel
    var onDismiss: () -> Void = {}

    private var pairedDevice: SetupDeviceRecord? {
        model.deviceSwitch.activeBlePairedDevice
    }

    private var deviceTitle: String {
        if let name = pairedDevice?.name, !name.isEmpty { return name }
        if let name = model.device.deviceName, !name.isEmpty { return name }
        return "No phone linked"
    }

    private var uniqueIdentifier: String {
        if let id = pairedDevice?.identity, !id.isEmpty { return id }
        return "Not paired"
    }

    private var endpointText: String? {
        if let ep = model.settings.endpoint, ep.hasAdb { return ep.address }
        if let cached = model.device.usableCachedAdbEndpoint { return "\(cached.address) (cached)" }
        if let ip = model.settings.endpoint?.ip, !ip.isEmpty, ip != "0.0.0.0" { return ip }
        return nil
    }

    private var statusColor: Color {
        if model.device.isAdbConnected { return .green }
        if shizukuPortHelp != nil { return .orange }
        if model.settings.endpoint?.hasAdb == true || model.device.usableCachedAdbEndpoint != nil { return .accentColor }
        return .secondary
    }

    private var statusText: String {
        if model.device.isAdbConnected { return "Connected" }
        if model.device.isAdbFetching { return "Fetching port…" }
        if model.device.isAdbConnecting { return "Connecting…" }
        if model.device.isAdbRefreshing { return "Refreshing…" }
        if model.device.isAdbHeldForScreenOn { return "Unlock phone to continue" }
        if model.settings.endpoint?.hasAdb == true { return "Port ready" }
        if model.device.usableCachedAdbEndpoint != nil { return "Cached port ready" }
        if !model.link.isGattConnected { return "Connect Bluetooth first" }
        return model.device.adbState.statusSummary
    }

    private var shizukuPortHelp: String? {
        switch model.device.adbState {
        case .noShizukuApp:
            return "No Shizuku-compatible service is active. Install and start Shizuku, or start Sui, then authorize AdbBle."
        case .shizukuStopped:
            return "Start Shizuku on the phone, then retry. Shizuku must stay running to fetch the wireless ADB port."
        case .shizukuNoPermission:
            return "Allow AdbBle in Shizuku on the phone, then retry."
        default:
            return nil
        }
    }

    private var action: DeviceStore.AdbNextAction {
        model.device.adbNextAction
    }

    private var actionTint: Color {
        switch action {
        case .disconnect: return .red
        case .refresh: return shizukuPortHelp != nil ? .orange : .secondary
        case .cancelScan: return .secondary
        case .scan: return model.link.bluetoothOK ? .accentColor : .secondary
        case .fetchEndpoint, .connect, .waiting: return .accentColor
        }
    }

    private var actionAccessibilityHint: String {
        let target = deviceTitle
        switch action {
        case .disconnect: return "Disconnects ADB from \(target) without stopping other devices"
        case .connect: return "Connects ADB to \(target)"
        case .fetchEndpoint: return "Fetches the wireless ADB port from \(target)"
        case .scan: return "Scans over Bluetooth for \(target)"
        case .cancelScan: return "Stops scanning for a phone"
        case .refresh: return "Checks ADB state for \(target)"
        case .waiting: return "Operation in progress"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            Divider().opacity(0.35)

            VStack(alignment: .leading, spacing: 8) {
                detailRow(label: "ID", value: uniqueIdentifier, isMonospaced: true)
                if let endpointText {
                    detailRow(label: "Host", value: endpointText, isMonospaced: true)
                }
            }

            Button {
                let wasConnected = model.device.isAdbConnected
                model.device.performAdbNextAction()
                if wasConnected {
                    onDismiss()
                }
            } label: {
                Text(action.title)
            }
            .buttonStyle(FlowActionButtonStyle(tint: actionTint, isLoading: action.isBusy))
            .frame(maxWidth: .infinity)
            .disabled(action.isBusy)
            .accessibilityLabel("\(action.title) ADB")
            .accessibilityHint(actionAccessibilityHint)
        }
        .padding(14)
        .frame(width: 248)
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(statusColor.opacity(0.16))
                    .frame(width: 30, height: 30)
                AdbIconShape()
                    .fill(statusColor, style: FillStyle(eoFill: true))
                    .frame(width: 15, height: 15)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(deviceTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(statusText)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Status: \(statusText)")
                    if let shizukuPortHelp {
                        HelpTooltip(
                            tooltip: shizukuPortHelp,
                            title: "Port unavailable without Shizuku",
                            tint: .orange
                        )
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func detailRow(label: String, value: String, isMonospaced: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .leading)
            Text(value)
                .font(.system(size: 11, weight: .medium, design: isMonospaced ? .monospaced : .default))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label): \(value)")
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
