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

    private var mounted: Bool { model.isStorageMounted }
    private var info: PhoneFs.DeviceInfo? { model.storageInfo }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }

    private var badgeIcon: String {
        mounted ? "iphone.gen3" : "iphone"
    }

    var body: some View {
        GlassGroup(spacing: 8) {
            VStack(alignment: .leading, spacing: 11) {
                header
                if mounted || info != nil {
                    capacity
                    footer
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: shape)
            .clipShape(shape)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: mounted)
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: model.isStorageBusy)
        .task(id: mounted) {
            // Mounting already read the facts; the refresh button covers the rest.
            guard mounted, model.storageInfoAt == nil else { return }
            await model.refreshStorageInfo()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 9) {
            LiquidGlassCircleSymbolBadge(
                systemImage: badgeIcon,
                tint: mounted ? Color.accentColor : .secondary,
                size: 32,
                symbolSize: 14,
                tintOpacity: mounted ? 0.20 : 0.08,
                isPulsing: model.isStorageBusy,
                trigger: badgeIcon
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(model.storageDisplayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    statusDot
                }
                Text(subtitle)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle((model.storageError != nil && !mounted) ? Color.orange : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .contentTransition(.interpolate)
            }

            Spacer(minLength: 6)

            if mounted {
                revealButton
                    .liquidGlassMatchedTransition()
            }
            mountButton
        }
    }

    /// Colour is the status: green mounted, amber error, grey idle.
    private var statusDot: some View {
        Circle()
            .fill(statusTint)
            .frame(width: 5, height: 5)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: statusTint)
    }

    /// The identity other apps show: what the phone is and what it runs.
    private var subtitle: String {
        if let error = model.storageError, !mounted { return error }
        if let info {
            var parts: [String] = []
            let brand = info.brand?.trimmingCharacters(in: .whitespaces) ?? ""
            let model = info.model?.trimmingCharacters(in: .whitespaces) ?? ""
            if !model.isEmpty {
                parts.append(model.lowercased().hasPrefix(brand.lowercased()) || brand.isEmpty
                             ? model
                             : "\(brand) \(model)")
            }
            if let os = info.os, !os.isEmpty { parts.append("Android \(os)") }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        if model.isStorageBusy { return "Mounting…" }
        return mounted ? "Mounted in Finder" : "Not mounted"
    }

    private var statusTint: Color {
        if model.storageError != nil, !mounted { return .orange }
        return mounted ? .green : .secondary.opacity(0.55)
    }

    // MARK: - Capacity

    private var capacity: some View {
        HStack(spacing: 12) {
            ring
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(freeText)
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text("free")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text(totalText)
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var ringTint: Color {
        guard let fraction = info?.usedFraction else { return .secondary }
        if fraction >= 0.90 { return .red }
        if fraction >= 0.78 { return .orange }
        return Color.accentColor
    }

    /// Free-space ring: the filled slice is used space, so "nearly full" reads
    /// at a glance without a percentage sentence.
    private var ring: some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.08), lineWidth: 5.5)
            if let fraction = info?.usedFraction {
                Circle()
                    .trim(from: 0, to: max(0.02, fraction))
                    .stroke(
                        ringTint,
                        style: StrokeStyle(lineWidth: 5.5, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .spring(response: 0.6, dampingFraction: 0.85), value: fraction)
            }
            Image(systemName: "sdcard")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(width: 44, height: 44)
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

    private var mountButton: some View {
        Button {
            model.toggleStorageMount()
        } label: {
            Group {
                if model.isStorageBusy {
                    ProgressView().controlSize(.mini)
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
