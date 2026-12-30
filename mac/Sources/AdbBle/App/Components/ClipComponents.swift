import SwiftUI

/// Liquid Glass Twin-Notch pill beneath the newest clip card.
/// Shows the icon-only Mac—Phone bridge when Smart Auto Sync is on (plus a
/// compact Pull button when Shizuku is unavailable), or the compact Pull / Push
/// capsule when off. Zero status words — tooltips and VoiceOver carry details.
struct ClipStatusCard: View {
    let model: AppModel
    var glassNamespace: Namespace.ID?

    @State private var flash = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isHolding: Bool {
        model.settings.isClipScreenGateEnabled && model.link.isGattConnected && !model.notifications.isPhoneScreenOn
    }

    private var showManualPullInAutoSync: Bool {
        model.device.phonePermissions["shizuku"] == false
    }

    private var shizukuClipboardHelp: String {
        if model.device.phonePermissions["overlay"] == true {
            return "Without Shizuku, background clipboard watching is unavailable. Manual Pull and Push use the phone's focus fallback, so keep the phone unlocked. Quick Tile, Share, and screenshot sync can still work."
        }
        return "Without Shizuku, background clipboard watching is unavailable. Enable Display over other apps for manual Pull and Push fallback; otherwise Pull uses cached history and Push may not apply. Quick Tile, Share, and screenshot sync can still work."
    }

    private var bridgeHelp: String {
        if showManualPullInAutoSync { return shizukuClipboardHelp }
        if isHolding {
            return "Turn on your phone screen to send clipboard items from Mac to phone, or turn off “Copy Only When Screen On” in Settings → Clipboard Sync."
        }
        switch model.link.smartLinkPhase {
        case .connected: return "Clipboard synced live"
        case .reconnecting: return "Reconnecting clipboard sync"
        case .sleeping, .off: return "Clipboard sync paused"
        }
    }

    private var tint: Color {
        if showManualPullInAutoSync { return .red }
        if isHolding { return .orange }
        guard model.settings.isSmartAutoSync else { return .secondary }
        switch model.link.smartLinkPhase {
        case .connected:    return .green
        case .reconnecting: return .orange
        case .sleeping, .off: return .secondary
        }
    }

    var body: some View {
        let content = Group {
            if model.settings.isSmartAutoSync {
                autoSyncNotch
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .center)))
            } else {
                manualNotch
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .center)))
            }
        }
        .frame(height: DeviceClipboardCard.notchHeight)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: model.settings.isSmartAutoSync)
        .onChange(of: model.clipboard.clipFeed.first?.id) { _, _ in
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 0.18)) { flash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                withAnimation(.easeOut(duration: 0.35)) { flash = false }
            }
        }

        if let glassNamespace {
            content.liquidGlassID("clipNotch", in: glassNamespace)
        } else {
            content
        }
    }

    private var autoSyncNotch: some View {
        HStack(spacing: 7) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)

            SyncFlowLane(
                tint: isHolding ? Color.orange : tint,
                isLive: !isHolding && !showManualPullInAutoSync && model.link.isGattConnected,
                isFlashing: flash,
                isHolding: isHolding
            )
            .frame(width: 48)

            Image(systemName: "iphone.gen3")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isHolding ? Color.orange : tint)
                .symbolReplaceTransition()

            if showManualPullInAutoSync {
                Button {
                    model.clipboard.pullClipboard()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("Pull")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.red.opacity(0.95))
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(Color.red.opacity(0.18), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(NotchPressButtonStyle())
                .disabled(!model.link.bluetoothOK || model.clipboard.isClipOperating)
                .opacity(model.link.bluetoothOK && !model.clipboard.isClipOperating ? 1 : 0.45)
                .help("Pull the newest phone clipboard to this Mac")
                .accessibilityLabel("Pull phone clipboard")
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, showManualPullInAutoSync ? 5 : 13)
        .frame(height: DeviceClipboardCard.notchHeight)
        .liquidGlass(in: Capsule())
        .help(bridgeHelp)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(bridgeHelp)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: showManualPullInAutoSync)
    }

    private var manualNotch: some View {
        HStack(spacing: 3) {
            notchActionButton(
                title: "Pull",
                systemImage: "arrow.down.to.line",
                help: "Pull the newest phone clipboard to this Mac"
            ) {
                model.clipboard.pullClipboard()
            }

            notchActionButton(
                title: "Push",
                systemImage: "arrow.up.to.line",
                help: "Push this Mac's clipboard to the phone"
            ) {
                model.clipboard.pushClipboard()
            }
        }
        .padding(.horizontal, 4)
        .frame(height: DeviceClipboardCard.notchHeight)
        .liquidGlass(in: Capsule())
        .disabled(!model.link.bluetoothOK || model.clipboard.isClipOperating)
        .opacity(model.link.bluetoothOK ? 1 : 0.5)
        .animation(.easeInOut(duration: 0.2), value: model.link.bluetoothOK)
    }

    private func notchActionButton(
        title: String,
        systemImage: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4.5) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.primary.opacity(0.92))
            .padding(.horizontal, 11)
            .frame(height: 24)
            .background(Color.primary.opacity(0.10), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(NotchPressButtonStyle())
        .help(help)
        .accessibilityLabel(title)
    }
}
