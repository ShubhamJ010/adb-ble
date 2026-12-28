import AppKit
import Observation
import SwiftUI

struct FolderSyncSettingsRow: View {
    let rule: FolderSyncRule
    let isSyncing: Bool
    let canSync: Bool
    let onRun: () -> Void
    let onPreview: () -> Void
    let onTogglePause: () -> Void
    let onReveal: () -> Void
    let onRemove: () -> Void

    static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    var effectiveStatus: FolderSyncRule.Status {
        rule.effectiveStatus(isSyncing: isSyncing)
    }

    var phonePath: String {
        FolderSyncRule.normalizedPhonePath(rule.phonePath)
    }

    var statusText: String {
        if isSyncing { return "Syncing…" }
        if rule.paused { return "Paused" }
        if effectiveStatus == .waitingPhone { return "Waiting for phone" }
        if effectiveStatus == .error { return rule.lastDetail ?? "Error" }
        if let last = rule.lastRunAt {
            return Self.relativeFormatter.localizedString(for: last, relativeTo: Date())
        }
        return rule.lastDetail ?? "Ready"
    }

    var triggerIcon: String? {
        rule.intervalMinutes > 0 ? "clock" : "link"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(effectiveStatus.uiColor.opacity(0.14))
                    .frame(width: 28, height: 28)
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(effectiveStatus.uiColor.opacity(0.24), lineWidth: 0.75)
                    )
                    .overlay {
                        Image(systemName: isSyncing ? "arrow.triangle.2.circlepath" : "folder.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(effectiveStatus.uiColor)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Image(systemName: effectiveStatus.symbolName)
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(effectiveStatus.uiColor)
                    .padding(1)
                    .background(Color(nsColor: .windowBackgroundColor), in: Circle())
            }
            .frame(width: 30, height: 30)
            .help(effectiveStatus.displayName)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(rule.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.96))
                        .lineLimit(1)
                    Image(systemName: rule.mode.symbolName)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 12)
                }
                HStack(spacing: 4) {
                    Text(phonePath)
                        .foregroundStyle(.secondary)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(statusText)
                        .foregroundStyle(effectiveStatus == .error ? Color.red : Color.secondary)
                }
                .font(.system(size: 11))
                .lineLimit(1)
                .truncationMode(.middle)
            }
            .help("\(rule.mode.displayName) · \(rule.macPath) ↔ \(phonePath)")

            Spacer(minLength: 8)

            SettingTag(
                icon: triggerIcon,
                text: rule.triggerLabel
            )
            .help(rule.triggerDescription)

            HStack(spacing: 2) {
                SettingIconButton(
                    symbol: "arrow.triangle.2.circlepath",
                    help: "Sync now",
                    isDisabled: !canSync,
                    action: onRun
                )
                SettingIconMenu(symbol: "ellipsis") {
                    Button("Preview (--dry-run)", action: onPreview)
                        .disabled(!canSync)
                    Button(rule.paused ? "Resume schedule" : "Pause schedule", action: onTogglePause)
                    Button("Reveal in Finder", action: onReveal)
                    Divider()
                    Button("Remove rule", role: .destructive, action: onRemove)
                }
            }
        }
        .frame(minHeight: 46)
        .padding(.vertical, 9)
    }
}
