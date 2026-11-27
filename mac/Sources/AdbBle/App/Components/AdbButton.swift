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
            Group {
                if model.isAdbConnecting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(iconColor)
                } else {
                    AdbIconShape()
                        .fill(iconColor, style: FillStyle(eoFill: true))
                        .frame(width: 16, height: 16)
                }
            }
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
    }

    private var infoPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("ADB")
                    .font(.system(size: 13, weight: .bold))
                Text(subtitleText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                infoRow(label: "Address", value: model.endpoint?.ip ?? "—")
                infoRow(label: "Transport", value: transportText)
                infoRow(label: "State", value: stateText, valueColor: model.isAdbConnected ? .green : .primary)
            }

            Divider().opacity(0.4)

            actionRow
        }
        .padding(12)
        .frame(width: 220)
    }

    private var subtitleText: String {
        if model.isAdbConnected {
            return "Connected over the wireless network."
        }
        return model.adbState.statusSummary
    }

    private var transportText: String {
        guard let ep = model.endpoint else { return "—" }
        return ep.hasAdb ? ep.address : ep.ip
    }

    private var stateText: String {
        if model.isAdbConnected { return "Device connected" }
        if model.isAdbConnecting { return "Connecting…" }
        if model.isAdbHeldForScreenOn { return "Waiting for phone screen" }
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
        if model.isAdbConnected {
            HStack(spacing: 6) {
                Button("Disconnect") {
                    model.adbDisconnect()
                    showInfo = false
                }
                .buttonStyle(FlowActionButtonStyle(tint: .red))
                .frame(maxWidth: .infinity)
            }
        } else if model.isAdbConnecting {
            Button {} label: {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text("Connecting…")
                        .contentTransition(.numericText())
                }
            }
            .buttonStyle(FlowActionButtonStyle(tint: .accentColor, isLoading: true))
            .frame(maxWidth: .infinity)
            .disabled(true)
        } else if model.isGattConnected && model.adbState.isSupported {
            Button("Connect") {
                if model.endpoint?.hasAdb == true {
                    model.adbConnect()
                } else {
                    model.enableAdb()
                }
            }
            .buttonStyle(FlowActionButtonStyle(tint: .accentColor, isLoading: model.isAdbConnecting))
            .frame(maxWidth: .infinity)
        } else if model.isGattConnected {
            Button {
                model.refreshAdb()
            } label: {
                if model.isAdbRefreshing {
                    HStack(spacing: 7) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text("Refreshing…")
                    }
                } else {
                    Text("Refresh")
                }
            }
            .buttonStyle(FlowActionButtonStyle(tint: .secondary, isLoading: model.isAdbRefreshing))
            .frame(maxWidth: .infinity)
            .disabled(model.isAdbRefreshing)
        } else {
            Button(model.isProbing ? "Cancel Scan" : "Scan Phone") {
                model.toggleProbe()
            }
            .buttonStyle(FlowActionButtonStyle(
                tint: model.isProbing ? .secondary : .accentColor,
                isLoading: model.isProbing
            ))
            .frame(maxWidth: .infinity)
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
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    let x = timeline.date.timeIntervalSinceReferenceDate
                    let travel = ((x.truncatingRemainder(dividingBy: 2.4) / 2.4) * 2.4) - 0.8
                    Rectangle()
                        .fill(
                            LinearGradient(
                                colors: [.clear, .white.opacity(0.38), .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: 28)
                        .rotationEffect(.degrees(12))
                        .offset(x: travel * 70)
                }
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            configuration.label
                .font(.system(size: isLarge ? 12 : 11, weight: .semibold))
                .foregroundStyle(.white)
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
