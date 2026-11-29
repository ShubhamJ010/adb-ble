import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Welcome

struct SetupWelcomeStep: View {
    let onStart: () -> Void
    let onSkip: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Spacer(minLength: 0)
                SetupEmblem(symbol: "sparkles", isActive: true, size: 58)
                Spacer(minLength: 0)
            }
            .padding(.top, 4)

            Text("Link this Mac to your Android phone.")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.94))
                .frame(maxWidth: .infinity, alignment: .center)
                .multilineTextAlignment(.center)

            VStack(spacing: 8) {
                featureRow("doc.on.clipboard.fill", "Clipboard and images in both directions")
                featureRow("bell.badge.fill", "Android notifications, calls, and media")
                featureRow("antenna.radiowaves.left.and.right", "Wireless ADB without touching the phone")
            }

            SetupNote(
                text: "The phone needs Wireless debugging on and both devices on the same Wi-Fi.",
                symbol: "wifi",
                tint: .accentColor
            )

            VStack(spacing: 7) {
                SetupPrimaryButton(title: "Get started", action: onStart)
                SetupSecondaryButton(title: "Not now", action: onSkip)
            }
            .padding(.top, 2)
        }
    }

    private func featureRow(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22, height: 22)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Connect

struct SetupConnectStep: View {
    let setup: SetupCoordinator
    let link: SetupLinkStatus
    let error: AppModel.ErrorPresentation?
    let onEnableADB: () -> Void
    let onReconnectLink: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Spacer(minLength: 0)
                SetupEmblem(
                    symbol: emblemSymbol,
                    tint: emblemTint,
                    isActive: setup.attachedDevice == nil && setup.isScanning
                )
                Spacer(minLength: 0)
            }
            .padding(.top, 2)

            // Same state the menu bar shows, so "Syncing…" never reads as a
            // setup bug.
            SetupLinkCard(link: link)

            if setup.attachedDevice == nil {
                VStack(alignment: .leading, spacing: 7) {
                    SetupInstructionRow(index: 1, text: "On the phone, open Developer options and turn on Wireless debugging.")
                    SetupInstructionRow(index: 2, text: "Keep the phone and this Mac on the same Wi-Fi.")
                    SetupInstructionRow(index: 3, text: "Approve the debugging prompt on the phone.")
                }
                waitingCard
            } else if let device = setup.attachedDevice {
                SetupDeviceCard(device: device, isRegistered: setup.attachedIsRegistered)
            }

            if let blocked = setup.blockedDevice, setup.attachedDevice == nil {
                SetupNote(
                    text: blocked.needsApproval
                        ? "Approve the debugging prompt on the phone, then check again."
                        : "The phone is attached but offline. Toggle Wireless debugging and retry.",
                    symbol: "exclamationmark.triangle.fill",
                    tint: .orange
                )
            }

            if setup.attachedDevice == nil, let error {
                SetupNote(text: error.detail, symbol: "exclamationmark.triangle.fill", tint: .orange)
            }

            if setup.attachedIsRegistered && !setup.allowsRegisteredDevice {
                registeredNote
            }

            actions
        }
    }

    private var emblemSymbol: String {
        guard setup.attachedDevice != nil else { return "iphone.gen3" }
        return "iphone.radiowaves.left.and.right"
    }

    private var emblemTint: Color {
        setup.attachedDevice == nil ? .secondary : .green
    }

    private var waitingCard: some View {
        HStack(alignment: .top, spacing: 9) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text("Waiting for a phone")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.94))
                Text(link.waitingHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var registeredNote: some View {
        VStack(alignment: .leading, spacing: 7) {
            SetupNote(
                text: "This phone is already set up. Attach a different phone to add it, or reconfigure this one.",
                symbol: "checkmark.circle.fill",
                tint: .green
            )
            Button("Reconfigure this phone anyway") {
                setup.allowsRegisteredDevice = true
            }
            .font(.system(size: 10.5, weight: .semibold))
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .padding(.leading, 2)
        }
    }

    @ViewBuilder
    private var actions: some View {
        VStack(spacing: 7) {
            if setup.attachedDevice != nil {
                SetupPrimaryButton(
                    title: "Continue",
                    isEnabled: setup.canContinueFromConnect,
                    action: setup.continueToInstall
                )
            } else if link.adbReady && link.gattConnected {
                // The cached address may be stale or the phone changed networks.
                // This re-asks the phone for its current IP and port.
                SetupPrimaryButton(title: "Refresh ADB from phone", action: onEnableADB)
            } else if link.canAskForADB {
                SetupPrimaryButton(title: "Ask phone for ADB", action: onEnableADB)
            } else if link.canReconnectLink {
                SetupPrimaryButton(title: "Reconnect phone", action: onReconnectLink)
            } else {
                SetupPrimaryButton(title: "Continue", isEnabled: false, action: {})
            }

            SetupSecondaryButton(
                title: "Check again",
                action: { Task { await setup.refreshDevices() } }
            )
        }
        .padding(.top, 2)
    }
}

// MARK: - Install

struct SetupInstallStep: View {
    let setup: SetupCoordinator
    let link: SetupLinkStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Spacer(minLength: 0)
                SetupEmblem(
                    symbol: setup.intent.installSymbol,
                    tint: setup.signerMatches == false ? .orange : .accentColor,
                    isActive: setup.activity.isWorking
                )
                Spacer(minLength: 0)
            }
            .padding(.top, 2)

            SettingCard {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(setup.apkName)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        signatureBadge
                    }
                    Text(setup.apkURL?.deletingLastPathComponent().path ?? "Release APK not found")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.vertical, 9)

                if let device = setup.attachedDevice {
                    SettingDivider()
                    SettingRow(title: "Target", subtitle: device.displayName) {
                        Image(systemName: "iphone.gen3")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }

                    SettingDivider()
                    SettingRow(title: "On the phone", subtitle: installedText) {
                        installedBadge
                    }

                    SettingDivider()
                    SettingRow(
                        title: "Bluetooth",
                        subtitle: link.gattConnected ? "App is running" : "Not linked yet"
                    ) {
                        Circle()
                            .fill(link.gattConnected ? Color.green : Color.secondary)
                            .frame(width: 6, height: 6)
                    }
                }
            }

            SetupNote(
                text: intentNote,
                symbol: setup.intent == .reinstall ? "exclamationmark.triangle.fill" : "lock.shield.fill",
                tint: setup.intent == .reinstall ? .orange : .green
            )

            if setup.needsReplace {
                VStack(alignment: .leading, spacing: 7) {
                    SetupNote(
                        text: "A copy signed with another key is installed. Replacing it clears the phone app's own settings.",
                        symbol: "exclamationmark.triangle.fill",
                        tint: .orange
                    )
                    SetupPrimaryButton(
                        title: "Replace installed app",
                        isLoading: setup.activity.isWorking,
                        isEnabled: setup.attachedDevice != nil
                    ) {
                        Task { await setup.replaceInstalledApp() }
                    }
                }
            } else {
                VStack(spacing: 7) {
                    SetupPrimaryButton(
                        title: setup.intent.installAction,
                        isLoading: setup.activity.isWorking,
                        isEnabled: setup.attachedDevice != nil && setup.hasStoredAPK && !setup.activity.isWorking
                    ) {
                        Task { await setup.install() }
                    }

                    if setup.isInstalled && setup.intent == .addPhone {
                        SetupSecondaryButton(
                            title: "Use installed app and continue",
                            isEnabled: !setup.activity.isWorking && !setup.isCheckingInstall
                        ) {
                            setup.continueWithInstalledApp()
                        }
                    }

                    SetupSecondaryButton(title: "Choose another APK…", isEnabled: !setup.activity.isWorking) {
                        chooseAPK()
                    }
                }
                .padding(.top, 2)
            }

            if !setup.permissionFailures.isEmpty {
                SetupNote(
                    text: "These permissions were not granted: \(setup.permissionFailures.joined(separator: ", ")). Grant them on the phone or the background link will stop.",
                    symbol: "hand.raised.fill",
                    tint: .orange
                )
            }

            if setup.activity != .idle {
                SetupActivityLine(activity: setup.activity)
            }

            if !setup.hasStoredAPK {
                SetupNote(
                    text: "No APK is bundled with this build. Run make android, then make install.",
                    symbol: "doc.badge.plus",
                    tint: .orange
                )
            }
        }
    }

    private var installedText: String {
        if setup.isCheckingInstall { return "Checking…" }
        return setup.isInstalled ? "Already installed" : "Not installed"
    }

    @ViewBuilder
    private var installedBadge: some View {
        if setup.isCheckingInstall {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 11, height: 11)
        } else {
            Image(systemName: setup.isInstalled ? "checkmark.circle.fill" : "circle.dashed")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(setup.isInstalled ? Color.green : Color.secondary)
                .symbolReplaceTransition()
        }
    }

    private var intentNote: String {
        switch setup.intent {
        case .addPhone:
            return "Only a build signed with this Mac's release key installs. If the app is already there and running over Bluetooth, you can skip the install."
        case .update:
            return "Updates replace the installed build in place. The phone app keeps its data and the link token."
        case .reinstall:
            return "Reinstalling removes the phone app and its settings first, then installs the pinned build and links it to this Mac again."
        }
    }

    private var signatureBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: setup.signerMatches == true ? "checkmark.shield.fill" : "shield.lefthalf.filled")
                .font(.system(size: 9.5, weight: .semibold))
            Text(signatureText)
                .font(.system(size: 9.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(signatureColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(signatureColor.opacity(0.12), in: Capsule(style: .continuous))
        .accessibilityElement(children: .combine)
        .help(signatureHelp)
    }

    private var signatureHelp: String {
        guard let digest = setup.signerDigest else {
            return "The signer is checked the first time you install."
        }
        return "SHA-256 \(digest.prefix(16))…"
    }

    private var signatureText: String {
        switch setup.signerMatches {
        case true: return "Release key"
        case false: return "Wrong key"
        case nil: return "Unchecked"
        }
    }

    private var signatureColor: Color {
        switch setup.signerMatches {
        case true: return .green
        case false: return .orange
        case nil: return .secondary
        }
    }

    private func chooseAPK() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Use APK"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setup.chooseAPK(url)
    }
}

// MARK: - Phone settings

struct SetupPreferencesStep: View {
    @Bindable var setup: SetupCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingCard {
                SettingRow(
                    title: "Link this Mac",
                    subtitle: "The phone accepts control only from this Mac",
                    tooltip: "Setup writes a per-install token to the phone over ADB. The Mac proves it holds the token before sending control commands over Bluetooth."
                ) {
                    resultBadge(setup.pairResult)
                }

                ForEach(PhoneOption.allCases) { option in
                    SettingDivider()
                    SettingRow(
                        title: option.title,
                        subtitle: option.detail,
                        tooltip: option.detail
                    ) {
                        HStack(spacing: 5) {
                            resultBadge(setup.preferenceResults[option] ?? .idle)
                            Toggle("", isOn: binding(for: option))
                                .labelsHidden()
                                .controlSize(.small)
                                .disabled(setup.isApplying)
                        }
                    }
                }
            }
            .toggleStyle(.switch)

            if setup.skippingInstall {
                SetupNote(
                    text: "Using the app already on the phone. Update or re-set up later if pairing or settings do not stick.",
                    symbol: "shippingbox",
                    tint: .orange
                )
            }

            SetupNote(
                text: "These are written over ADB. Only the options you leave on are sent to the phone.",
                symbol: "terminal.fill",
                tint: .secondary
            )

            SetupPrimaryButton(
                title: "Apply and finish",
                isLoading: setup.isApplying,
                isEnabled: !setup.isApplying && setup.attachedDevice != nil
            ) {
                Task { await setup.applyPreferences() }
            }

            if setup.attachedDevice == nil {
                SetupNote(
                    text: "The phone disconnected. Reconnect it over ADB before applying.",
                    symbol: "cable.connector.slash",
                    tint: .orange
                )
            }

            SetupActivityLine(activity: setup.activity)
        }
    }

    private func binding(for option: PhoneOption) -> Binding<Bool> {
        Binding(
            get: { setup.preferences.isEnabled(option) },
            set: { setup.preferences.set(option, $0) }
        )
    }

    @ViewBuilder
    private func resultBadge(_ activity: SetupCoordinator.Activity) -> some View {
        switch activity {
        case .idle:
            EmptyView()
        case .working:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 11, height: 11)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.green)
                .symbolReplaceTransition()
        case .failure:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.orange)
                .symbolReplaceTransition()
        }
    }
}

// MARK: - Done

struct SetupDoneStep: View {
    let record: SetupDeviceRecord?
    let intent: SetupIntent
    let activity: SetupCoordinator.Activity
    let onFinish: () -> Void
    let onAddAnother: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Spacer(minLength: 0)
                SetupEmblem(symbol: "checkmark.seal.fill", tint: .green, isActive: true, size: 58)
                Spacer(minLength: 0)
            }
            .padding(.top, 4)

            VStack(spacing: 3) {
                Text(doneHeadline)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                if let record {
                    Text(record.model.isEmpty ? record.serial : record.model)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .multilineTextAlignment(.center)

            VStack(alignment: .leading, spacing: 7) {
                doneRow("The menu bar shows the link and battery")
                doneRow("Clipboard and images sync both ways")
                doneRow("Notifications arrive while the link is live")
            }

            // A phone can register while one setting still failed. Do not hide that.
            if case .failure = activity {
                SetupActivityLine(activity: activity)
            }

            SetupNote(
                text: "Manage phones and settings from the Settings tab. The wizard stays available for another phone.",
                symbol: "gearshape",
                tint: .secondary
            )

            VStack(spacing: 7) {
                SetupPrimaryButton(title: "Done", action: onFinish)
                SetupSecondaryButton(title: "Set up another phone", action: onAddAnother)
            }
            .padding(.top, 2)
        }
    }

    private var doneHeadline: String {
        let name = record?.name ?? "Your phone"
        switch intent {
        case .addPhone: return "\(name) is ready"
        case .update: return "\(name) is up to date"
        case .reinstall: return "\(name) is set up again"
        }
    }

    private func doneRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }
}
