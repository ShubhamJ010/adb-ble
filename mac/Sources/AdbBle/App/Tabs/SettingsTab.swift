import AppKit
import Observation
import SwiftUI

/// Settings panes shown in the Loop-style sidebar.
struct AddFolderSyncSheet: View {
    @Environment(\.dismiss) var dismiss
    let existingIds: Set<String>
    let onSave: (FolderSyncRule) -> Void

    @State var macPath = ""
    @State var phonePath = ""
    @State var mode: FolderSyncRule.Mode = .pull
    @State var intervalMinutes = 180

    static let intervals: [(String, Int)] = [
        ("Manual", 0), ("30 min", 30), ("1 hour", 60),
        ("3 hours", 180), ("12 hours", 720), ("24 hours", 1440), ("3 days", 4320)
    ]

    var canSave: Bool {
        let trimmedPhone = phonePath.trimmingCharacters(in: .whitespacesAndNewlines)
        return !macPath.isEmpty && !trimmedPhone.isEmpty && !trimmedPhone.split(separator: "/").contains("..")
    }

    var modeSubtitle: String {
        switch mode {
        case .pull: return "Copies new files from the phone to the Mac"
        case .copy: return "Copies new files from the Mac to the phone"
        case .bisync: return "Two-way sync between both folders"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.accentColor.gradient)
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text("Add Synced Folder")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Pair a folder on this Mac with a folder on your phone.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            SettingCard {
                SettingRow(
                    title: "Mac folder",
                    subtitle: macPath.isEmpty ? "Choose a folder on this Mac" : macPath
                ) {
                    Button("Choose…") { pickFolder() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                SettingDivider()
                SettingRow(
                    title: "Phone folder",
                    subtitle: "Path on the phone, for example /Pictures/Sync"
                ) {
                    TextField("/Pictures/Folder", text: $phonePath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 168)
                        .accessibilityLabel("Phone folder")
                }
                SettingDivider()
                SettingRow(title: "Mode", subtitle: modeSubtitle) {
                    Picker("Mode", selection: $mode) {
                        Text("Pull (Phone → Mac)").tag(FolderSyncRule.Mode.pull)
                        Text("Copy (Mac → Phone)").tag(FolderSyncRule.Mode.copy)
                        Text("Two-way (Bisync)").tag(FolderSyncRule.Mode.bisync)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 165)
                    .accessibilityLabel("Mode")
                }
                SettingDivider()
                SettingRow(
                    title: "Schedule",
                    subtitle: "Runs on connect and repeats while connected"
                ) {
                    Picker("Schedule", selection: $intervalMinutes) {
                        ForEach(Self.intervals, id: \.1) { label, mins in
                            Text(label).tag(mins)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 100)
                    .accessibilityLabel("Schedule")
                }
            }

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add Folder") { save() }
                    .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                    .frame(width: 96)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .opacity(canSave ? 1 : 0.45)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    func save() {
        let cleanPhone = FolderSyncRule.normalizedPhonePath(
            phonePath.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let rule = FolderSyncRule(
            id: FolderSyncRule.uniqueSlug(from: macPath, existingIds: existingIds),
            macPath: macPath,
            phonePath: cleanPhone,
            mode: mode,
            intervalMinutes: intervalMinutes,
            paused: false,
            readOnly: false,
            applyVisuals: true,
            lastRunAt: nil,
            lastStatus: .waitingPhone,
            lastDetail: "Ready",
            lastFileCount: nil,
            lastBytes: nil
        )
        onSave(rule)
        dismiss()
    }

    func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            macPath = url.path
            if phonePath.isEmpty {
                phonePath = "/\(url.lastPathComponent)"
            }
        }
    }
}
