import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Welcome

struct SetupWelcomeStep: View {
    var body: some View {
        VStack(spacing: 12) {
            SetupEmblem(symbol: "sparkles", isActive: true, size: 52)

            VStack(spacing: 3) {
                Text("Link This Mac to Your Android Phone")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text("Clipboard, notifications, files, and wireless ADB in one menu bar app.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 0) {
                featureRow("doc.on.clipboard.fill", "Copy text, links, and images both ways")
                SetupCardDivider()
                featureRow("bell.badge.fill", "Get Android notifications, calls, and media")
                SetupCardDivider()
                featureRow("antenna.radiowaves.left.and.right", "Use wireless ADB without touching the phone")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
            )

            SetupNote(
                text: "Connect the phone with a USB cable or Wireless debugging on the same Wi-Fi.",
                symbol: "cable.connector",
                tint: .accentColor
            )

            HStack(alignment: .top, spacing: 5) {
                HelpTooltip(tooltip: ShizukuHelpContent.setup, title: "Shizuku setup", tint: .red)
                Text("Wireless ADB needs Shizuku or Sui. Bluetooth works without it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func featureRow(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Connect

struct SetupConnectStep: View {
    @Bindable var setup: SetupCoordinator
    let link: SetupLinkStatus
    let error: AppModel.ErrorPresentation?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if setup.intent.usesBluetoothInConnect {
                SetupLinkCard(link: link)
            }

            if !setup.isAdbAvailable {
                SetupNote(
                    text: "adb not found. Install Android platform-tools or set $ADB.",
                    symbol: "exclamationmark.triangle.fill",
                    tint: .orange
                )
            }

            if setup.readyDevices.isEmpty {
                if setup.intent.usesBluetoothInConnect {
                    VStack(alignment: .leading, spacing: 6) {
                        SetupInstructionRow(index: 1, text: "Keep the phone near this Mac. Open the ADB BLE app on it.")
                        SetupInstructionRow(index: 2, text: "Keep both devices on the same Wi-Fi for wireless ADB.")
                    }
                    waitingCard(hint: link.waitingHint)
                } else {
                    newPhoneConnectContent
                }
            } else {
                deviceListSection
            }

            if let blocked = setup.blockedDevice {
                SetupNote(
                    text: blocked.needsApproval
                        ? "Approve the debugging prompt on \(blocked.displayName), then check again."
                        : "\(blocked.displayName) is attached but offline. Reconnect debugging and retry.",
                    symbol: "exclamationmark.triangle.fill",
                    tint: .orange
                )
            }

            if setup.intent.usesBluetoothInConnect, setup.attachedDevice == nil, let error {
                SetupNote(text: error.detail, symbol: "exclamationmark.triangle.fill", tint: .orange)
            }

            if setup.attachedIsRegistered && !setup.allowsRegisteredDevice {
                SetupNote(
                    text: "This phone is already set up. Connect another phone above, or reconfigure it.",
                    symbol: "checkmark.circle.fill",
                    tint: .green
                )
            }
        }
    }

    @ViewBuilder
    private var deviceListSection: some View {
        let ready = setup.readyDevices
        let selectable = ready.count > 1

        VStack(alignment: .leading, spacing: 8) {
            if selectable {
                Text("Select a phone (\(ready.count) connected)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            ForEach(ready) { device in
                SetupDeviceRow(
                    device: device,
                    isRegistered: setup.isRegistered(device),
                    isSelected: setup.attachedDevice?.serial == device.serial,
                    isSelectable: selectable,
                    onSelect: { setup.selectDevice(device) }
                )
            }

            if !setup.intent.usesBluetoothInConnect {
                SetupInlineButton(
                    title: setup.showAddNewConnection ? "Hide Connection Options" : "Connect Another Phone",
                    systemImage: setup.showAddNewConnection ? "minus" : "plus"
                ) {
                    setup.showAddNewConnection.toggle()
                }

                if setup.showAddNewConnection {
                    newPhoneConnectContent
                        .padding(.top, 2)
                }
            }
        }
    }

    @ViewBuilder
    private var newPhoneConnectContent: some View {
        Picker("Connection method", selection: $setup.connectMethod) {
            ForEach(SetupConnectMethod.allCases) { method in
                Text(method.rawValue).tag(method)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()

        if setup.connectMethod == .usb {
            VStack(alignment: .leading, spacing: 6) {
                SetupInstructionRow(index: 1, text: "Plug the phone into this Mac with a USB cable.")
                SetupInstructionRow(index: 2, text: "Turn on USB debugging in Developer options.")
                SetupInstructionRow(index: 3, text: "Approve the debugging prompt on the phone.")
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                SetupInstructionRow(index: 1, text: "Turn on Wireless debugging on the same Wi-Fi.")
                SetupInstructionRow(index: 2, text: "First time on this Mac? Pair with the 6-digit code, then connect.")
            }
            wirelessCard
            SetupActivityLine(activity: setup.activity)
        }

        if setup.readyDevices.isEmpty && setup.isAdbAvailable {
            waitingCard(hint: "Scanning for a phone over ADB…")
        }
    }

    private var wirelessCard: some View {
        SetupCard {
            VStack(alignment: .leading, spacing: 6) {
                Text("Pair (first time)")
                    .font(.subheadline.weight(.semibold))
                HStack(spacing: 6) {
                    TextField("IP:port", text: $setup.wirelessPairAddress)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .accessibilityLabel("Pairing address")
                    TextField("Code", text: $setup.wirelessPairCode)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .frame(width: 72)
                        .accessibilityLabel("Pairing code")
                    SetupInlineButton(
                        title: "Pair",
                        isLoading: setup.activity.isWorking
                    ) {
                        Task { await setup.pairWireless() }
                    }
                }
            }
            .padding(.vertical, 6)

            SetupCardDivider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Connect")
                    .font(.subheadline.weight(.semibold))
                HStack(spacing: 6) {
                    TextField("IP:port", text: $setup.wirelessConnectAddress)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .accessibilityLabel("Wireless debugging address")
                        .onSubmit {
                            Task { await setup.connectWireless() }
                        }
                    SetupInlineButton(
                        title: "Connect",
                        isLoading: setup.activity.isWorking
                    ) {
                        Task { await setup.connectWireless() }
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }

    private func waitingCard(hint: String) -> some View {
        HStack(alignment: .center, spacing: 9) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text("Waiting for a phone")
                    .font(.callout.weight(.medium))
                Text(hint)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Connect actions: check again, plus the one useful primary action for this state.
struct SetupConnectFooter: View {
    let setup: SetupCoordinator
    let link: SetupLinkStatus
    let onEnableADB: () -> Void
    let onReconnectLink: () -> Void

    var body: some View {
        SetupFooter {
            SetupSecondaryButton(title: "Check Again", systemImage: "arrow.clockwise") {
                Task { await setup.refreshDevices() }
            }
            Spacer(minLength: 0)
            primaryAction
        }
    }

    @ViewBuilder
    private var primaryAction: some View {
        if let device = setup.attachedDevice {
            if setup.attachedIsRegistered && !setup.allowsRegisteredDevice {
                SetupPrimaryButton(title: "Reconfigure \(device.displayName)") {
                    setup.allowsRegisteredDevice = true
                }
            } else {
                SetupPrimaryButton(
                    title: "Continue",
                    isEnabled: setup.canContinueFromConnect,
                    action: setup.continueToInstall
                )
            }
        } else if setup.intent.usesBluetoothInConnect {
            if link.adbReady && link.gattConnected {
                // The cached address may be stale or the phone changed networks.
                // This re-asks the phone for its current IP and port.
                SetupPrimaryButton(title: "Refresh ADB from Phone", action: onEnableADB)
            } else if link.canAskForADB {
                SetupPrimaryButton(title: "Ask Phone for ADB", action: onEnableADB)
            } else if link.canReconnectLink {
                SetupPrimaryButton(
                    title: link.reconnecting ? "Connecting…" : "Reconnect Phone",
                    isLoading: link.reconnecting,
                    action: onReconnectLink
                )
            }
        }
    }
}

// MARK: - Install

struct SetupInstallStep: View {
    let setup: SetupCoordinator
    let link: SetupLinkStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SetupCard {
                HStack(spacing: 6) {
                    Text(setup.apkName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(setup.apkURL?.deletingLastPathComponent().path ?? "Release APK not found")
                    Spacer(minLength: 4)
                    signatureBadge
                }
                .frame(minHeight: 34)
                .padding(.vertical, 4)

                if let device = setup.attachedDevice {
                    SetupCardDivider()
                    SetupRow(title: "Target", subtitle: device.displayName) {
                        Image(systemName: "iphone.gen3")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }

                    SetupCardDivider()
                    SetupRow(title: "On the phone", subtitle: installedText) {
                        installedBadge
                    }

                    SetupCardDivider()
                    SetupRow(title: "Shizuku / Sui", subtitle: shizukuInstalledText) {
                        shizukuInstalledBadge
                    }

                    if setup.intent.usesBluetoothInConnect {
                        SetupCardDivider()
                        SetupRow(
                            title: "Bluetooth",
                            subtitle: link.gattConnected ? "App is running" : "Not linked yet"
                        ) {
                            Circle()
                                .fill(link.gattConnected ? Color.green : Color.secondary.opacity(0.5))
                                .frame(width: 7, height: 7)
                                .accessibilityLabel(link.gattConnected ? "Connected" : "Not connected")
                        }
                    }
                }
            }

            SetupNote(
                text: intentNote,
                symbol: setup.intent == .reinstall || setup.needsReplace ? "exclamationmark.triangle.fill" : "lock.shield.fill",
                tint: setup.intent == .reinstall || setup.needsReplace ? .orange : .green
            )

            if setup.needsReplace {
                SetupNote(
                    text: "A copy signed with another key is installed. Replacing it clears the phone app's own settings.",
                    symbol: "exclamationmark.triangle.fill",
                    tint: .orange
                )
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

    private var shizukuInstalledText: String {
        if link.shizukuReady == true { return "Ready" }
        if setup.isCheckingInstall { return "Checking…" }
        guard let installed = setup.hasShizukuManagerInstalled else { return "Not checked" }
        return installed ? "Installed" : "Not detected"
    }

    @ViewBuilder
    private var shizukuInstalledBadge: some View {
        if setup.isCheckingInstall {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 11, height: 11)
        } else if link.shizukuReady == true || setup.hasShizukuManagerInstalled == true {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
                .accessibilityLabel("Ready")
        } else if setup.hasShizukuManagerInstalled == false {
            HelpTooltip(
                tooltip: "No supported Shizuku manager app or live Shizuku API was detected. Install and start Shizuku, or start Sui, then authorize AdbBle. Sui is module-based, so setup detects it only while its API is active.",
                title: "Shizuku not detected",
                tint: .red
            )
        } else {
            Image(systemName: "circle.dashed")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityLabel("Not checked")
        }
    }

    @ViewBuilder
    private var installedBadge: some View {
        if setup.isCheckingInstall {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 11, height: 11)
        } else {
            Image(systemName: setup.isInstalled ? "checkmark.circle.fill" : "circle.dashed")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(setup.isInstalled ? Color.green : Color.secondary)
                .symbolReplaceTransition()
                .accessibilityLabel(setup.isInstalled ? "Installed" : "Not installed")
        }
    }

    private var intentNote: String {
        switch setup.intent {
        case .addPhone:
            return "Only a build signed with this Mac's release key installs. If the app is already installed, you can skip installing."
        case .update:
            return "Updates replace the installed build in place. The phone app keeps its data and the link token."
        case .reinstall:
            return "Reinstalling removes the phone app and its settings first, then installs the pinned build and links it to this Mac again."
        }
    }

    private var signatureBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: setup.signerMatches == true ? "checkmark.shield.fill" : "shield.lefthalf.filled")
            Text(signatureText)
                .lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(signatureColor)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(signatureColor.opacity(0.14), in: Capsule(style: .continuous))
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
}

/// Install actions: pick another APK on the left, install or replace on the right.
struct SetupInstallFooter: View {
    let setup: SetupCoordinator

    var body: some View {
        SetupFooter {
            SetupSecondaryButton(title: "Choose APK…", systemImage: "folder", isEnabled: !setup.activity.isWorking) {
                chooseAPK()
            }
            if setup.isInstalled && setup.intent == .addPhone && !setup.needsReplace {
                SetupSecondaryButton(
                    title: "Use Installed App",
                    isEnabled: !setup.activity.isWorking && !setup.isCheckingInstall
                ) {
                    setup.continueWithInstalledApp()
                }
            }
            Spacer(minLength: 0)
            if setup.needsReplace {
                SetupPrimaryButton(
                    title: "Replace App",
                    isLoading: setup.activity.isWorking,
                    isEnabled: setup.attachedDevice != nil
                ) {
                    Task { await setup.replaceInstalledApp() }
                }
            } else {
                SetupPrimaryButton(
                    title: setup.intent.installAction,
                    isLoading: setup.activity.isWorking,
                    isEnabled: setup.attachedDevice != nil && setup.hasStoredAPK && !setup.activity.isWorking
                ) {
                    Task { await setup.install() }
                }
            }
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
        VStack(alignment: .leading, spacing: 10) {
            SetupCard {
                SetupRow(
                    title: "Link this Mac",
                    subtitle: "The phone accepts control only from this Mac",
                    tooltip: "Setup writes a per-install token to the phone over ADB. The Mac proves it holds the token before sending control commands over Bluetooth."
                ) {
                    resultBadge(setup.pairResult)
                }

                ForEach(PhoneOption.allCases) { option in
                    SetupCardDivider()
                    SetupRow(
                        title: option.title,
                        subtitle: option.detail,
                        tooltip: option.detail
                    ) {
                        HStack(spacing: 6) {
                            resultBadge(setup.preferenceResults[option] ?? .idle)
                            Toggle("", isOn: binding(for: option))
                                .labelsHidden()
                                .controlSize(.small)
                                .disabled(setup.isApplying)
                                .accessibilityLabel(option.title)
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

            if setup.attachedDevice == nil {
                SetupNote(
                    text: "The phone disconnected. Reconnect it over ADB before applying.",
                    symbol: "cable.connector.slash",
                    tint: .orange
                )
            }

            if setup.activity != .idle {
                SetupActivityLine(activity: setup.activity)
            }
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
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
                .symbolReplaceTransition()
                .accessibilityLabel("Applied")
        case .failure:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
                .symbolReplaceTransition()
                .accessibilityLabel("Failed")
        }
    }
}

// MARK: - Done

struct SetupDoneStep: View {
    let record: SetupDeviceRecord?
    let intent: SetupIntent
    let link: SetupLinkStatus
    var hasShizukuManager = false
    var shizukuActivity: SetupCoordinator.Activity = .idle
    let activity: SetupCoordinator.Activity
    let onInstallShizuku: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                SetupEmblem(symbol: "checkmark.seal.fill", tint: .green, isActive: true, size: 42)
                VStack(alignment: .leading, spacing: 1) {
                    Text(doneHeadline)
                        .font(.title3.weight(.semibold))
                    if let record {
                        Text(record.model.isEmpty ? record.serial : record.model)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }

            SetupLinkCard(link: link, showAdb: false)

            VStack(alignment: .leading, spacing: 4) {
                doneRow("Menu bar shows the link and battery")
                doneRow("Clipboard and images sync both ways")
                doneRow("Notifications arrive while the link is live")
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if link.shizukuReady == false {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 5) {
                        HelpTooltip(
                            tooltip: ShizukuHelpContent.setup,
                            title: "Shizuku setup",
                            tint: hasShizukuManager ? .orange : .red
                        )
                        Text(hasShizukuManager
                            ? "Shizuku is installed. Start it and allow AdbBle for wireless ADB."
                            : "Shizuku is not installed. It is needed for wireless ADB wake.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    SetupInlineButton(
                        title: hasShizukuManager ? "Start Shizuku" : "Install Shizuku (thedjchi fork)",
                        isEnabled: !shizukuActivity.isWorking,
                        action: onInstallShizuku
                    )
                    if shizukuActivity != .idle {
                        SetupActivityLine(activity: shizukuActivity)
                    }
                }
            }

            // A phone can register while one setting still failed. Do not hide that.
            if case .failure = activity {
                SetupActivityLine(activity: activity)
            }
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
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

struct SetupDoneFooter: View {
    let setup: SetupCoordinator
    let link: SetupLinkStatus
    let onReconnectLink: () -> Void

    var body: some View {
        SetupFooter {
            if link.canReconnectLink {
                SetupSecondaryButton(
                    title: link.reconnecting ? "Connecting…" : "Connect Bluetooth",
                    isLoading: link.reconnecting,
                    action: onReconnectLink
                )
            }
            SetupSecondaryButton(title: "Set Up Another Phone") {
                setup.presentAddPhone()
            }
            Spacer(minLength: 0)
            SetupPrimaryButton(title: "Done") {
                setup.finish()
            }
        }
    }
}
