import SwiftUI

/// Onboarding shell inside the menu bar popover. The wizard replaces the tab
/// content while it is presented, so the popover has one focus at a time.
struct SetupFlowView: View {
    @Bindable var setup: SetupCoordinator
    let link: SetupLinkStatus
    /// Last connection error the menu bar would show, so setup can explain a
    /// dead endpoint instead of silently waiting.
    let error: AppModel.ErrorPresentation?
    let onEnableADB: () -> Void
    let onReconnectLink: () -> Void
    /// Height budget left after the header and step rail on this display.
    var maxContentHeight: CGFloat = 372
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            SetupStepRail(step: setup.step)
            AdaptiveScrollView(maxHeight: max(220, maxContentHeight)) {
                stepContent
                    .id(setup.step)
                    .transition(
                        .asymmetric(
                            insertion: .opacity.combined(with: .offset(y: reduceMotion ? 0 : 8)),
                            removal: .opacity
                        )
                    )
            }
            .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88), value: setup.step)
        }
        .onDisappear {
            // Closing the popover keeps the wizard where it is; only polling stops.
            setup.pauseScan()
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(setup.currentStepTitle)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white.opacity(0.96))
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if setup.step != .welcome {
                Button {
                    setup.back()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                        .liquidGlass(tint: .secondary, tintOpacity: 0.16, interactive: true, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(setup.activity.isWorking || setup.isApplying)
                .help("Back")
                .accessibilityLabel("Back")
            }
            Button {
                setup.finish()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
                    .liquidGlass(tint: .secondary, tintOpacity: 0.16, interactive: true, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(setup.activity.isWorking || setup.isApplying)
            .help(setup.activity.isWorking || setup.isApplying ? "Finish the current step first" : "Close setup")
            .accessibilityLabel("Close setup")
        }
    }

    private var subtitle: String {
        switch setup.step {
        case .welcome: return "One phone, one minute"
        case .connect:
            if setup.intent.usesBluetoothInConnect {
                return link.adbReady ? link.adbText : "Ask phone for ADB or plug in USB"
            }
            return setup.attachedDevice != nil ? "Phone attached over ADB" : "Plug in USB or connect over Wi-Fi"
        case .install:
            switch setup.intent {
            case .addPhone: return "Pinned build, installed over ADB"
            case .update: return "Replaces the app, keeps its data"
            case .reinstall: return "Fresh install, then link and settings"
            }
        case .preferences: return "Written over ADB"
        case .done: return "Link is live"
        }
    }

    @ViewBuilder
    private var stepContent: some View {
        switch setup.step {
        case .welcome:
            SetupWelcomeStep(
                onStart: { setup.goToConnect() },
                onSkip: { setup.dismiss() }
            )
        case .connect:
            SetupConnectStep(
                setup: setup,
                link: link,
                error: error,
                onEnableADB: onEnableADB,
                onReconnectLink: onReconnectLink
            )
        case .install:
            SetupInstallStep(setup: setup, link: link)
        case .preferences:
            SetupPreferencesStep(setup: setup)
        case .done:
            SetupDoneStep(
                record: setup.lastSetup,
                intent: setup.intent,
                link: link,
                hasShizukuManager: setup.hasShizukuManagerInstalled == true,
                shizukuActivity: setup.shizukuActivity,
                activity: setup.activity,
                onReconnectLink: onReconnectLink,
                onInstallShizuku: { Task { await setup.installShizuku() } },
                onFinish: { setup.finish() },
                onAddAnother: { setup.presentAddPhone() }
            )
        }
    }
}
