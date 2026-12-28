import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SetupDoneStep: View {
    let record: SetupDeviceRecord?
    let intent: SetupIntent
    let link: SetupLinkStatus
    var hasShizukuManager = false
    var shizukuActivity: SetupCoordinator.Activity = .idle
    let activity: SetupCoordinator.Activity
    let onInstallShizuku: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                SetupEmblem(symbol: "checkmark.seal.fill", tint: .green, isActive: true, size: 46)
                VStack(alignment: .leading, spacing: 2) {
                    Text(doneHeadline)
                        .font(.title3.weight(.bold))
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

            VStack(alignment: .leading, spacing: 7) {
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

    var doneHeadline: String {
        let name = record?.name ?? "Your phone"
        switch intent {
        case .addPhone: return "\(name) is ready"
        case .update: return "\(name) is up to date"
        case .reinstall: return "\(name) is set up again"
        }
    }

    func doneRow(_ text: String) -> some View {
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
