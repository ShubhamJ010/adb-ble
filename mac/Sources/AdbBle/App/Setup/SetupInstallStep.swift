import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SetupInstallStep: View {
    let setup: SetupCoordinator
    let link: SetupLinkStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SetupCard {
                HStack(spacing: 8) {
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

    var installedText: String {
        if setup.isCheckingInstall { return "Checking…" }
        return setup.isInstalled ? "Already installed" : "Not installed"
    }

    var shizukuInstalledText: String {
        if link.shizukuReady == true { return "Ready" }
        if setup.isCheckingInstall { return "Checking…" }
        guard let installed = setup.hasShizukuManagerInstalled else { return "Not checked" }
        return installed ? "Installed" : "Not detected"
    }

    @ViewBuilder
    var shizukuInstalledBadge: some View {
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
    var installedBadge: some View {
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

    var intentNote: String {
        switch setup.intent {
        case .addPhone:
            return "Only a build signed with this Mac's release key installs. If the app is already installed, you can skip installing."
        case .update:
            return "Updates replace the installed build in place. The phone app keeps its data and the link token."
        case .reinstall:
            return "Reinstalling removes the phone app and its settings first, then installs the pinned build and links it to this Mac again."
        }
    }

    var signatureBadge: some View {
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

    var signatureHelp: String {
        guard let digest = setup.signerDigest else {
            return "The signer is checked the first time you install."
        }
        return "SHA-256 \(digest.prefix(16))…"
    }

    var signatureText: String {
        switch setup.signerMatches {
        case true: return "Release key"
        case false: return "Wrong key"
        case nil: return "Unchecked"
        }
    }

    var signatureColor: Color {
        switch setup.signerMatches {
        case true: return .green
        case false: return .orange
        case nil: return .secondary
        }
    }
}
