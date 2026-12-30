import AppKit
import SwiftUI

extension DeviceStorageCard {
    @ViewBuilder
    var idleSubtitle: some View {
        if !model.folderSyncSession.folderSyncRules.isEmpty {
            let count = model.folderSyncSession.folderSyncRules.count
            let folderLabel = count == 1 ? "1 folder" : "\(count) folders"
            let latestRun = model.folderSyncSession.folderSyncRules.compactMap(\.lastRunAt).max()
            let labelText: String = {
                guard let latestRun else { return folderLabel }
                let ago = Self.relativeSyncFormatter.localizedString(for: latestRun, relativeTo: Date())
                return "\(folderLabel) · \(ago)"
            }()
            Button {
                syncListShown.toggle()
            } label: {
                Text(labelText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(syncListShown || syncAnchorHover ? .primary : .secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .onHover { syncAnchorHover = $0 }
            .popover(isPresented: $syncListShown, arrowEdge: .bottom) {
                VStack(spacing: 4) {
                    ForEach(model.folderSyncSession.folderSyncRules) { rule in
                        FolderSyncRow(
                            rule: rule,
                            isSyncing: model.folderSyncSession.activeFolderSyncId == rule.id,
                            canSync: model.link.isGattConnected && model.folderSyncSession.activeFolderSyncId == nil,
                            onRun: {
                                syncListShown = false
                                Task { await model.folderSyncSession.runFolderSync(id: rule.id, reason: "manual") }
                            },
                            onPreview: {
                                syncListShown = false
                                Task { await model.folderSyncSession.runFolderSync(id: rule.id, dryRun: true, reason: "manual") }
                            },
                            onTogglePause: {
                                _ = model.folderSyncSession.setFolderSyncPaused(id: rule.id, paused: !rule.paused)
                            },
                            onReveal: {
                                NSWorkspace.shared.open(URL(fileURLWithPath: rule.macPath))
                            },
                            onRemove: {
                                _ = model.folderSyncSession.removeFolderSyncRule(id: rule.id)
                            }
                        )
                    }
                }
                .padding(8)
                .frame(width: 308)
                .onHover { syncPopoverHover = $0 }
            }
            .task(id: syncAnchorHover || syncPopoverHover) {
                if syncAnchorHover || syncPopoverHover {
                    syncListShown = true
                } else {
                    try? await Task.sleep(for: .milliseconds(250))
                    if !syncAnchorHover && !syncPopoverHover { syncListShown = false }
                }
            }
            .accessibilityLabel("Synced folders")
        } else {
            Text("Ready")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    var mountButton: some View {
        Button {
            model.storage.toggleStorageMount()
        } label: {
            HStack(spacing: 5) {
                if model.storage.isStorageBusy {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(accentLight)
                } else {
                    Image(systemName: mounted ? "eject.fill" : "mount.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .symbolReplaceTransition()
                }
                Text(mounted ? "Eject" : "Mount")
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(accentLight)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .contentShape(Capsule())
            .liquidGlass(
                tint: accentDeep,
                tintOpacity: mounted ? 0.55 : 0.85,
                interactive: true,
                in: Capsule()
            )
            .liquidGlassID("storageMount", in: glass)
        }
        .buttonStyle(.plain)
        .disabled(!model.link.isGattConnected || model.storage.isStorageBusy)
        .opacity(model.link.isGattConnected ? 1 : 0.4)
        .help(mounted
            ? (model.device.deviceName.map { "Unmount \($0) storage" } ?? "Unmount Android storage")
            : (model.device.deviceName.map { "Mount \($0) storage in Finder" } ?? "Mount Android storage in Finder"))
        .accessibilityLabel(mounted
            ? (model.device.deviceName.map { "Unmount \($0) storage" } ?? "Unmount Android storage")
            : (model.device.deviceName.map { "Mount \($0) storage in Finder" } ?? "Mount Android storage in Finder"))
    }

    var revealButton: some View {
        Button {
            guard let path = model.storage.storageMountPath else { return }
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "folder")
                    .font(.system(size: 10, weight: .semibold))
                Text("Finder")
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .contentShape(Capsule())
            .liquidGlass(tint: nil, interactive: true, in: Capsule())
            .liquidGlassID("storageReveal", in: glass)
        }
        .buttonStyle(.plain)
        .disabled(!mounted)
        .help("Show in Finder")
        .accessibilityLabel(model.device.deviceName.map { "Show \($0) storage in Finder" } ?? "Show Android storage in Finder")
    }

    var refreshButton: some View {
        Button {
            Task { await model.storage.refreshStorageInfo() }
        } label: {
            Group {
                if model.storage.isStorageRefreshing {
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
        .accessibilityLabel(model.device.deviceName.map { "Refresh \($0) capacity" } ?? "Refresh Android capacity")
    }

    // MARK: - Formatting

    /// Finder's Folder colour is a name in global preferences (`Blue`, `Purple`,
    /// `Yellow`, …) and `Other` for a custom colour. The names map to the colours
    /// Finder actually paints its folder icons with, so the mount button follows
    /// the Folder colour setting instead of the text-highlight accent.
    static func readFinderFolderTint() -> Color {
        if let name = UserDefaults.standard.string(forKey: "AppleIconAppearanceTintColor")?.lowercased(),
           let tint = folderTintColors[name] {
            return Color(nsColor: tint)
        }
        // `Other` keeps the custom colour outside the global domain, so fall back
        // to the icon Finder draws for that colour.
        return folderIconTint().map(Color.init(nsColor:)) ?? Color(nsColor: .controlAccentColor)
    }

    static func folderIconTint() -> NSColor? {
        let side = 32
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: side,
            pixelsHigh: side,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSWorkspace.shared.icon(for: .folder).draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()

        // The icon is a coloured body plus a white sheet; averaging the opaque
        // pixels lands on the body colour that Finder paints.
        var sum = (r: 0.0, g: 0.0, b: 0.0, n: 0.0)
        for y in 0..<side {
            for x in 0..<side {
                guard let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      pixel.alphaComponent > 0.9 else { continue }
                sum.r += Double(pixel.redComponent)
                sum.g += Double(pixel.greenComponent)
                sum.b += Double(pixel.blueComponent)
                sum.n += 1
            }
        }

        guard sum.n > 0 else { return nil }
        return NSColor(
            srgbRed: sum.r / sum.n,
            green: sum.g / sum.n,
            blue: sum.b / sum.n,
            alpha: 1
        )
    }

    static func bytes(_ value: Int64) -> String {
        byteFormatter.string(fromByteCount: value)
    }

    /// Two significant digits, so "5.3/8.2 GB" fits one pill.
    static func gigabytes(_ value: Int64) -> String {
        let gb = Double(value) / 1_000_000_000
        return gb >= 10 ? String(format: "%.0f", gb) : String(format: "%.1f", gb)
    }

    /// Compact rate for the pill: "12.3M", "840K", "—" before the first big copy.
    static func rate(_ bytesPerSecond: Double?) -> String {
        guard let bytesPerSecond else { return "—" }
        if bytesPerSecond < 1_000 { return "0" }
        if bytesPerSecond < 1_000_000 {
            return bytesPerSecond < 10_000
                ? String(format: "%.1fK", bytesPerSecond / 1_000)
                : String(format: "%.0fK", bytesPerSecond / 1_000)
        }
        return bytesPerSecond < 10_000_000
            ? String(format: "%.1fM", bytesPerSecond / 1_000_000)
            : String(format: "%.0fM", bytesPerSecond / 1_000_000)
    }

    /// Spelled out for the tooltip, where there is room for units.
    static func rateLong(_ bytesPerSecond: Double?) -> String {
        guard let bytesPerSecond else { return "—" }
        if bytesPerSecond >= 1_000_000 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
        }
        return String(format: "%.0f KB/s", bytesPerSecond / 1_000)
    }
}
