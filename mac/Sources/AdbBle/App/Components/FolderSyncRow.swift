import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FolderSyncRow: View {
    let rule: FolderSyncRule
    let isSyncing: Bool
    let canSync: Bool
    let onRun: () -> Void
    let onPreview: () -> Void
    let onTogglePause: () -> Void
    let onReveal: () -> Void
    let onRemove: () -> Void

    var effectiveStatus: FolderSyncRule.Status {
        rule.effectiveStatus(isSyncing: isSyncing)
    }

    static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    var statusText: String {
        if isSyncing { return "Syncing…" }
        if rule.paused { return "Paused" }
        if effectiveStatus == .waitingPhone { return "Waiting" }
        if effectiveStatus == .error { return "Error" }
        if let date = rule.lastRunAt {
            return Self.relativeDateFormatter.localizedString(for: date, relativeTo: Date())
        }
        return rule.lastDetail ?? "Ready"
    }

    var body: some View {
        HStack(spacing: 8) {
            SettingStatusIcon(
                symbol: effectiveStatus.symbolName,
                tint: effectiveStatus.uiColor,
                size: 13
            )
            .help(effectiveStatus.displayName)

            HStack(spacing: 4) {
                Text(rule.displayName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: rule.mode.symbolName)
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 3) {
                Image(systemName: rule.intervalMinutes > 0 ? "clock" : "link")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(rule.triggerLabel)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 6)
            .frame(height: 16)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .help(rule.triggerDescription)

            Spacer(minLength: 4)

            Text(statusText)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(effectiveStatus == .error ? Color.red : .secondary)
                .monospacedDigit()
                .lineLimit(1)

            Button(action: onRun) {
                Group {
                    if isSyncing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                }
                .foregroundStyle(.primary)
                .frame(width: 22, height: 22)
                .contentShape(Circle())
                .liquidGlass(tint: nil, interactive: true, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSync || isSyncing)
            .opacity(canSync || isSyncing ? 1 : 0.4)
            .help("Sync \(rule.displayName) now")
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
        )
        .contextMenu {
            Button("Sync Now", action: onRun).disabled(!canSync || isSyncing)
            Button("Preview Changes (Dry Run)", action: onPreview).disabled(!canSync || isSyncing)
            Divider()
            Button(rule.paused ? "Resume Sync" : "Pause Sync", action: onTogglePause)
            Button("Show in Finder", action: onReveal)
            Divider()
            Button("Remove Sync Rule", role: .destructive, action: onRemove)
        }
    }
}
