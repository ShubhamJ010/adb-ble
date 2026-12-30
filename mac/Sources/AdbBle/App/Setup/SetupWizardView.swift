import AppKit
import SwiftUI

enum SetupWizardLayout {
    static let width: CGFloat = 620
    static let defaultHeight: CGFloat = 560
    static let minHeight: CGFloat = 360
    static let cornerRadius: CGFloat = 28
    static var size: NSSize { NSSize(width: width, height: defaultHeight) }
}

/// Floating setup wizard shell: header, timeline, one animated step body, and a
/// pinned footer that holds the actions. No scrolling; the panel height follows
/// the current step so no space is wasted.
struct SetupWizardView: View {
    let model: AppModel
    var onHeightChange: (CGFloat) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var setup: SetupCoordinator { model.setup }

    private var isLocked: Bool {
        setup.activity.isWorking || setup.isApplying
    }

    private var linkStatus: SetupLinkStatus {
        SetupLinkStatus(
            bluetoothOn: model.link.bluetoothOK,
            gattConnected: model.link.isGattConnected,
            reconnecting: model.link.smartLinkPhase == .reconnecting,
            adbReady: model.device.isAdbConnected,
            shizukuReady: model.device.phonePermissions["shizuku"],
            endpoint: model.settings.endpoint,
            phoneName: model.device.deviceName
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SetupWizardHeader(
                title: setup.currentStepTitle,
                subtitle: subtitle,
                step: setup.step,
                isLocked: isLocked,
                onBack: { setup.back() },
                onClose: { setup.finish() }
            )
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 14)

            SetupStepRail(step: setup.step)
                .padding(.horizontal, 28)
                .padding(.bottom, 14)

            Divider()
                .opacity(0.6)

            stepContent
                .id(setup.step)
                .padding(.horizontal, 28)
                .padding(.top, 18)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .transition(stepTransition)

            footer
                .id(setup.step)
                .transition(.opacity)
        }
        .frame(width: SetupWizardLayout.width, alignment: .top)
        .background(SetupPanelBackground())
        .clipShape(RoundedRectangle(cornerRadius: SetupWizardLayout.cornerRadius, style: .continuous))
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: SetupWizardHeightKey.self, value: proxy.size.height)
            }
        )
        .onPreferenceChange(SetupWizardHeightKey.self) { height in
            onHeightChange(height)
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.32), value: setup.step)
    }

    private var stepTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 6)),
            removal: .opacity
        )
    }

    private var subtitle: String {
        switch setup.step {
        case .welcome:
            return "Connect one phone to this Mac"
        case .connect:
            if setup.intent.usesBluetoothInConnect {
                return linkStatus.adbReady ? linkStatus.adbText : "Ask the phone for ADB, or plug in USB"
            }
            return setup.attachedDevice != nil ? "Phone found over ADB" : "Plug in USB or use Wireless debugging"
        case .install:
            switch setup.intent {
            case .addPhone: return "Installs the pinned phone app over ADB"
            case .update: return "Replaces the phone app and keeps its data"
            case .reinstall: return "Fresh install, then link and settings"
            }
        case .preferences:
            return "Sent to the phone over ADB"
        case .done:
            return "The link is live"
        }
    }

    @ViewBuilder
    private var stepContent: some View {
        switch setup.step {
        case .welcome:
            SetupWelcomeStep()
        case .connect:
            SetupConnectStep(
                setup: setup,
                link: linkStatus,
                error: model.device.errorPresentation
            )
        case .install:
            SetupInstallStep(setup: setup, link: linkStatus)
        case .preferences:
            SetupPreferencesStep(setup: setup)
        case .done:
            SetupDoneStep(
                record: setup.lastSetup,
                intent: setup.intent,
                link: linkStatus,
                hasShizukuManager: setup.hasShizukuManagerInstalled == true,
                shizukuActivity: setup.shizukuActivity,
                activity: setup.activity,
                onInstallShizuku: { Task { await setup.installShizuku() } }
            )
        }
    }

    @ViewBuilder
    private var footer: some View {
        switch setup.step {
        case .welcome:
            SetupFooter {
                Spacer(minLength: 0)
                SetupSecondaryButton(title: "Not Now") { setup.dismiss() }
                SetupPrimaryButton(title: "Get Started") { setup.goToConnect() }
            }
        case .connect:
            SetupConnectFooter(
                setup: setup,
                link: linkStatus,
                onEnableADB: { model.device.enableAdb() },
                onReconnectLink: {
                    guard !model.ble.isProbing else { return }
                    model.link.forceReconnectSmartLink()
                }
            )
        case .install:
            SetupInstallFooter(setup: setup)
        case .preferences:
            SetupFooter {
                Spacer(minLength: 0)
                SetupPrimaryButton(
                    title: "Apply and Finish",
                    isLoading: setup.isApplying,
                    isEnabled: !setup.isApplying && setup.attachedDevice != nil
                ) {
                    Task { await setup.applyPreferences() }
                }
            }
        case .done:
            SetupDoneFooter(
                setup: setup,
                link: linkStatus,
                onReconnectLink: {
                    guard !model.ble.isProbing else { return }
                    model.link.forceReconnectSmartLink()
                }
            )
        }
    }
}

/// Reports the natural wizard height so the panel can fit each step.
private struct SetupWizardHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Wizard header: step title, subtitle, back and close.
struct SetupWizardHeader: View {
    let title: String
    let subtitle: String
    let step: SetupStep
    let isLocked: Bool
    let onBack: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.title2.weight(.bold))
                    .contentTransition(.opacity)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(SetupWindowDragArea())

            if step != .welcome {
                Button(action: onBack) {
                    Image(systemName: "chevron.left")
                        .frame(width: 24, height: 24)
                }
                .setupGlassButtonStyle(.circle)
                .controlSize(.large)
                .disabled(isLocked)
                .help("Back")
                .accessibilityLabel("Back")
            }

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .frame(width: 24, height: 24)
            }
            .setupGlassButtonStyle(.circle)
            .controlSize(.large)
            .disabled(isLocked)
            .help(isLocked ? "Finish the current step first" : "Close setup")
            .accessibilityLabel("Close setup")
        }
    }
}
