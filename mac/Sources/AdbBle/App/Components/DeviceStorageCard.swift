import AppKit
import SwiftUI

/// Phone storage on the Device tab: capacity ring, hardware facts and the mount
/// switch on one neutral card, so `/sdcard` reads as part of the device rather
/// than a settings row. The loopback WebDAV server mounts under the phone's
/// share path (`/Volumes/<DeviceName>`).
struct DeviceStorageCard: View {
    @Bindable var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glass
    @State private var finderFolderTint: Color = Self.readFinderFolderTint()

    private var mounted: Bool { model.isStorageMounted }
    private var info: PhoneFs.DeviceInfo? { model.storageInfo }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }

    var body: some View {
        GlassGroup(spacing: 8) {
            if mounted {
                VStack(alignment: .leading, spacing: 11) {
                    HStack(alignment: .top, spacing: 10) {
                        capacity
                        Spacer(minLength: 8)
                        HStack(spacing: 7) {
                            revealButton
                                .liquidGlassMatchedTransition()
                            mountButton
                        }
                    }
                    footer
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04), in: shape)
                .clipShape(shape)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .leading)),
                    removal: .opacity
                ))
            } else {
                compactMountButton
                    .frame(maxWidth: .infinity)
                    .frame(height: 56)
                    .background(Color.primary.opacity(0.04), in: shape)
                    .clipShape(shape)
                    .transition(.asymmetric(
                        insertion: .opacity,
                        removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .leading))
                    ))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: mounted)
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: model.isStorageBusy)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            finderFolderTint = Self.readFinderFolderTint()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            finderFolderTint = Self.readFinderFolderTint()
        }
        .task(id: mounted) {
            // Mounting already read the facts; the refresh button covers the rest.
            guard mounted, model.storageInfoAt == nil else { return }
            await model.refreshStorageInfo()
        }
    }

    // MARK: - Capacity

    private var capacity: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(freeText)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: freeText)
            Text(totalText)
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private var freeText: String {
        guard let free = info?.free else { return "—" }
        return Self.bytes(free)
    }

    private var totalText: String {
        guard let total = info?.total else {
            return mounted ? "Reading capacity…" : "Not mounted"
        }
        let percent = info?.usedFraction.map { Int(($0 * 100).rounded()) } ?? 0
        return "of \(Self.bytes(total)) · \(percent)% used"
    }

    // MARK: - Footer

    /// Symbol-only stat strip plus refresh: uptime, RAM, root entry count.
    private var footer: some View {
        HStack(spacing: 6) {
            if let up = Self.uptime(info?.uptime) {
                factPill("clock", value: up, help: "Phone uptime")
            }
            if let used = info?.ramUsed, let total = info?.ram {
                factPill("memorychip", value: "\(Self.gigabytes(used))/\(Self.gigabytes(total)) GB", help: "Memory in use")
            }
            if let items = model.storageRootItems {
                factPill("folder", value: items == 1 ? "1 item" : "\(items) items", help: "Items in /sdcard")
            }
            Spacer(minLength: 0)
            if let at = model.storageInfoAt {
                Text(at, format: .dateTime.hour().minute())
                    .font(.system(size: 9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            refreshButton
        }
    }

    private func factPill(_ symbol: String, value: String, help: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .frame(height: 20)
        .background(Color.primary.opacity(0.05), in: Capsule())
        .help(help)
    }

    // MARK: - Glass buttons

    private var compactMountButton: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(finderFolderTint.opacity(model.isStorageBusy ? 0.08 : 0.18))
                if model.isStorageBusy {
                    ProgressView().controlSize(.mini)
                        .tint(finderFolderTint)
                } else {
                    Image(systemName: "externaldrive.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(finderFolderTint)
                }
            }
            .frame(width: 40, height: 40)
            .overlay {
                Circle()
                    .stroke(finderFolderTint.opacity(model.isStorageBusy ? 0.72 : 0), lineWidth: 1.5)
                    .scaleEffect(model.isStorageBusy ? 1.28 : 1)
                    .opacity(model.isStorageBusy ? 0 : 0.72)
                    .animation(
                        reduceMotion ? nil : .easeOut(duration: 1.15).repeatForever(autoreverses: false),
                        value: model.isStorageBusy
                    )
            }
            .shadow(
                color: finderFolderTint.opacity(model.isStorageBusy ? 0.52 : 0),
                radius: model.isStorageBusy ? 9 : 0
            )
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.6).repeatForever(autoreverses: true), value: model.isStorageBusy)

            Text("Mount SD Card")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .center)
                .lineLimit(1)

            Button {
                model.toggleStorageMount()
            } label: {
                HStack(spacing: 5) {
                    if model.isStorageBusy {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(finderFolderTint)
                        Text("Mounting")
                            .font(.system(size: 10.5, weight: .semibold))
                    } else {
                        Image(systemName: "mount.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Mount")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                }
                .foregroundStyle(finderFolderTint)
                .frame(height: 34)
                .padding(.horizontal, 9)
                .liquidGlass(
                    tint: finderFolderTint,
                    tintOpacity: model.isStorageBusy ? 0.42 : 0.22,
                    interactive: true,
                    in: Capsule()
                )
                .shadow(
                    color: finderFolderTint.opacity(model.isStorageBusy ? 0.45 : 0),
                    radius: model.isStorageBusy ? 8 : 0
                )
            }
            .buttonStyle(.plain)
            .disabled(!model.isGattConnected || model.isStorageBusy)
            .opacity(model.isGattConnected ? 1 : 0.4)
            .help("Mount phone storage in Finder")
            .accessibilityLabel("Mount phone storage in Finder")
        }
        .padding(.horizontal, 8)
    }

    private var mountButton: some View {
        Button {
            model.toggleStorageMount()
        } label: {
            Group {
                if model.isStorageBusy {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(Color.accentColor)
                } else {
                    Image(systemName: mounted ? "eject.fill" : "arrow.down.to.line")
                        .font(.system(size: 11.5, weight: .semibold))
                        .symbolReplaceTransition()
                }
            }
            .foregroundStyle(mounted ? Color.primary : Color.accentColor)
            .frame(width: 30, height: 30)
            .contentShape(Circle())
            .liquidGlass(
                tint: mounted ? nil : Color.accentColor,
                tintOpacity: mounted ? 0 : 0.22,
                interactive: true,
                in: Circle()
            )
            .liquidGlassID("storageMount", in: glass)
        }
        .buttonStyle(.plain)
        .disabled(!model.isGattConnected || model.isStorageBusy)
        .opacity(model.isGattConnected ? 1 : 0.4)
        .help(mounted ? "Unmount phone storage" : "Mount phone storage in Finder")
        .accessibilityLabel(mounted ? "Unmount phone storage" : "Mount phone storage in Finder")
    }

    private var revealButton: some View {
        Button {
            guard let path = model.storageMountPath else { return }
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        } label: {
            Image(systemName: "folder")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.primary)
                .frame(width: 30, height: 30)
                .contentShape(Circle())
                .liquidGlass(tint: nil, interactive: true, in: Circle())
                .liquidGlassID("storageReveal", in: glass)
        }
        .buttonStyle(.plain)
        .disabled(!mounted)
        .help("Show in Finder")
        .accessibilityLabel("Show phone storage in Finder")
    }

    private var refreshButton: some View {
        Button {
            Task { await model.refreshStorageInfo() }
        } label: {
            Group {
                if model.isStorageRefreshing {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .foregroundStyle(.secondary)
            .frame(width: 22, height: 22)
            .contentShape(Circle())
            .liquidGlass(tint: nil, interactive: true, in: Circle())
            .liquidGlassID("storageRefresh", in: glass)
        }
        .buttonStyle(.plain)
        .disabled(!mounted)
        .help("Refresh capacity")
        .accessibilityLabel("Refresh phone capacity")
    }

    // MARK: - Formatting

    /// macOS exposes the Icon & Widget folder tint in global preferences.
    /// Reading it keeps this button in sync with Finder's Folder colour setting,
    /// including custom colours, instead of using the text-highlight accent.
    private static func readFinderFolderTint() -> Color {
        let standard = UserDefaults.standard
        if let raw = standard.string(forKey: "AppleIconAppearanceCustomTintColor") {
            let components = raw
                .split(whereSeparator: \.isWhitespace)
                .compactMap(Double.init)
            if components.count >= 3 {
                let nsColor = NSColor(
                    srgbRed: components[0],
                    green: components[1],
                    blue: components[2],
                    alpha: components.count >= 4 ? components[3] : 1
                )
                return Color(nsColor: nsColor)
            }
        }
        return Color(nsColor: .controlAccentColor)
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB]
        formatter.countStyle = .file
        formatter.isAdaptive = true
        return formatter
    }()

    private static func bytes(_ value: Int64) -> String {
        byteFormatter.string(fromByteCount: value)
    }

    /// Two significant digits, so "5.3/8.2 GB" fits one pill.
    private static func gigabytes(_ value: Int64) -> String {
        let gb = Double(value) / 1_000_000_000
        return gb >= 10 ? String(format: "%.0f", gb) : String(format: "%.1f", gb)
    }

    private static func uptime(_ seconds: Double?) -> String? {
        guard let seconds, seconds >= 60 else { return nil }
        let total = Int(seconds)
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }
}
