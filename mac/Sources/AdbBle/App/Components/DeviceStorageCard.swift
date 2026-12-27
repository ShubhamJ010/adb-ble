import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Android storage on the Device tab: capacity ring, hardware facts and the mount
/// switch on one neutral card, so `/sdcard` reads as part of the device rather
/// than a settings row. The loopback WebDAV server mounts under the phone's
/// share path (`/Volumes/<DeviceName>`).
struct DeviceStorageCard: View {
    @Bindable var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glass
    @State private var finderFolderTint: Color = Self.readFinderFolderTint()
    /// Hover state for the footer pills: the row only fits them truncated.
    @State private var expandedPill: FooterPill?
    /// Pointer position inside the card, for the accent glow that follows it.
    @State private var hoverPoint: CGPoint?
    @State private var isHoveringCard = false
    @State private var syncListShown = false
    @State private var syncAnchorHover = false
    @State private var syncPopoverHover = false

    private var mounted: Bool { model.isStorageMounted }
    private var info: PhoneFs.DeviceInfo? { model.storageInfo }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }
    /// The mount section borrows Finder's Folder colour: buttons read darker,
    /// text reads lighter, so the accent stays legible on the dark card.
    private var accentDeep: Color { Self.shade(finderFolderTint, toward: .black, by: 0.34) }
    private var accentLight: Color { Self.shade(finderFolderTint, toward: .white, by: 0.44) }

    var body: some View {
        GlassGroup(spacing: 8) {
            ZStack {
                    cardBackground
                    if mounted {
                        VStack(alignment: .leading, spacing: 11) {
                            HStack(alignment: .top, spacing: 10) {
                                capacity
                                Spacer(minLength: 8)
                                HStack(spacing: 6) {
                                    revealButton
                                        .liquidGlassMatchedTransition()
                                    mountButton
                                }
                            }
                            footer
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .leading)),
                            removal: .opacity
                        ))
                    } else {
                        compactMountButton
                            .frame(maxWidth: .infinity)
                            .frame(height: 56)
                            .transition(.asymmetric(
                                insertion: .opacity,
                                removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .leading))
                            ))
                    }
                }
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(
                        Color.primary.opacity(isHoveringCard ? 0.14 : 0.08),
                        lineWidth: 0.75
                    )
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isHoveringCard)
                )
                .onContinuousHover(coordinateSpace: .local, perform: trackHover)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: mounted)
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: model.isStorageBusy)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            finderFolderTint = Self.readFinderFolderTint()
        }
        .task(id: mounted) {
            // Mounting already read the facts; this covers a failed first read.
            guard mounted, model.storageInfoAt == nil else { return }
            await model.refreshStorageInfo()
        }
    }

    // MARK: - Surface

    /// Neutral card fill matching the cards above, with a soft accent glow
    /// under the pointer behind the clear glass surface.
    private var cardBackground: some View {
        GeometryReader { geo in
            ZStack {
                Color.primary.opacity(0.04)
                if let point = hoverPoint {
                    RadialGradient(
                        colors: [
                            finderFolderTint.opacity(0.42),
                            finderFolderTint.opacity(0.12),
                            finderFolderTint.opacity(0)
                        ],
                        center: UnitPoint(
                            x: point.x / max(geo.size.width, 1),
                            y: point.y / max(geo.size.height, 1)
                        ),
                        startRadius: 0,
                        endRadius: max(geo.size.width, geo.size.height) * 0.85
                    )
                    .opacity(isHoveringCard ? 1 : 0)
                    .animation(
                        reduceMotion ? nil : .interactiveSpring(response: 0.2, dampingFraction: 0.9),
                        value: point
                    )
                }
            }
        }
    }

    private func trackHover(_ phase: HoverPhase) {
        switch phase {
        case .active(let point):
            hoverPoint = point
            if !isHoveringCard {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                    isHoveringCard = true
                }
            }
        case .ended:
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.32)) {
                isHoveringCard = false
            }
            hoverPoint = nil
        }
    }

    private static func shade(_ color: Color, toward target: NSColor, by amount: CGFloat) -> Color {
        // Catalog colours cannot be blended; pin both to sRGB first or the
        // blend silently fails and the button keeps the plain accent.
        guard let base = NSColor(color).usingColorSpace(.sRGB),
              let other = target.usingColorSpace(.sRGB) else { return color }
        return Color(nsColor: base.blended(withFraction: amount, of: other) ?? base)
    }

    // MARK: - Capacity

    private var capacity: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(freeText)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundStyle(accentLight)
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

    /// A footer pill that can be hovered to show its full text; the 260 pt row
    /// only fits them truncated, so the hovered one gets the room and its
    /// neighbours give way.
    private enum FooterPill {
        case speed
        case ram
        case items
    }

    /// Symbol-only stat strip plus refresh: Wi-Fi peak, RAM, root entry count.
    private var footer: some View {
        HStack(spacing: 6) {
            speedPill
                .layoutPriority(expandedPill == .speed ? 1 : 0)
            if let used = info?.ramUsed, let total = info?.ram {
                factPill(.ram, "memorychip",
                         value: "\(Self.gigabytes(used))/\(Self.gigabytes(total)) GB",
                         help: "Memory in use")
                    .layoutPriority(expandedPill == .ram ? 1 : 0)
            }
            if let items = model.storageRootItems {
                factPill(.items, "folder",
                         value: items == 1 ? "1 item" : "\(items) items",
                         help: "Items in /sdcard")
                    .layoutPriority(expandedPill == .items ? 1 : 0)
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
        // Subtle spring so a pill widening pushes its neighbours over instead of
        // snapping; the overshoot is small by design.
        .animation(
            reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8),
            value: expandedPill
        )
    }

    private func factPill(_ pill: FooterPill, _ symbol: String, value: String, help: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(accentDeep.opacity(0.9))
            Text(value)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(accentLight.opacity(0.9))
                .monospacedDigit()
                .lineLimit(1)
        }
        .fixedSize(horizontal: expandedPill == pill, vertical: false)
        .padding(.horizontal, 7)
        .frame(height: 20)
        .liquidGlass(tint: nil, in: Capsule())
        .help(help)
        .onHover { hover(in: pill, $0) }
    }

    /// One pill, two directions: the best WebDAV throughput seen on this link,
    /// so it stays put between refreshes instead of sampling idle traffic.
    private var speedPill: some View {
        Text("↓\(Self.rate(model.storagePeakDown))  ↑\(Self.rate(model.storagePeakUp))")
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(accentLight.opacity(0.9))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: expandedPill == .speed, vertical: false)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .liquidGlass(tint: nil, in: Capsule())
            .help("Best WebDAV speed on this Wi-Fi · \(Self.rateLong(model.storagePeakDown)) down · \(Self.rateLong(model.storagePeakUp)) up")
            .onHover { hover(in: .speed, $0) }
    }

    /// Only the pill under the pointer expands; leaving it must not clear a pill
    /// that another hover already claimed.
    private func hover(in pill: FooterPill, _ inside: Bool) {
        if inside {
            expandedPill = pill
        } else if expandedPill == pill {
            expandedPill = nil
        }
    }

    // MARK: - Glass buttons

    private var compactMountButton: some View {
        HStack(spacing: 10) {
            LiquidGlassCircleSymbolBadge(
                systemImage: "externaldrive.fill",
                tint: finderFolderTint,
                size: 36,
                symbolSize: 16,
                tintOpacity: model.isStorageBusy ? 0.36 : 0.24,
                isPulsing: model.isStorageBusy,
                trigger: model.isStorageBusy
            )

            VStack(alignment: .leading, spacing: 1) {
                Text("Mount SD Card")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(accentLight)
                    .lineLimit(1)
                idleSubtitle
            }

            Spacer(minLength: 4)

            Button {
                model.toggleStorageMount()
            } label: {
                HStack(spacing: 5) {
                    if model.isStorageBusy {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(accentLight)
                        Text("Mounting")
                            .font(.system(size: 10.5, weight: .semibold))
                    } else {
                        Image(systemName: "mount.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Mount")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                }
                .foregroundStyle(accentLight)
                .frame(height: 30)
                .padding(.horizontal, 11)
                .contentShape(Capsule())
                .liquidGlass(
                    tint: accentDeep,
                    tintOpacity: model.isStorageBusy ? 0.85 : 0.60,
                    interactive: true,
                    in: Capsule()
                )
                .liquidGlassID("storageMount", in: glass)
                .shadow(
                    color: accentDeep.opacity(model.isStorageBusy ? 0.5 : 0.28),
                    radius: model.isStorageBusy ? 8 : 4,
                    y: 2
                )
            }
            .buttonStyle(.plain)
            .disabled(!model.isGattConnected || model.isStorageBusy)
            .opacity(model.isGattConnected ? 1 : 0.4)
            .help(model.deviceName.map { "Mount \($0) storage in Finder" } ?? "Mount Android storage in Finder")
            .accessibilityLabel(model.deviceName.map { "Mount \($0) storage in Finder" } ?? "Mount Android storage in Finder")
        }
        .padding(.horizontal, 10)
    }

    @ViewBuilder
    private var idleSubtitle: some View {
        if !model.folderSyncRules.isEmpty {
            let count = model.folderSyncRules.count
            let folderLabel = count == 1 ? "1 folder" : "\(count) folders"
            let latestRun = model.folderSyncRules.compactMap(\.lastRunAt).max()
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
                    ForEach(model.folderSyncRules) { rule in
                        FolderSyncRow(
                            rule: rule,
                            isSyncing: model.activeFolderSyncId == rule.id,
                            canSync: model.isGattConnected && model.activeFolderSyncId == nil,
                            onRun: {
                                syncListShown = false
                                Task { await model.runFolderSync(id: rule.id, reason: "manual") }
                            },
                            onPreview: {
                                syncListShown = false
                                Task { await model.runFolderSync(id: rule.id, dryRun: true, reason: "manual") }
                            },
                            onTogglePause: {
                                _ = model.setFolderSyncPaused(id: rule.id, paused: !rule.paused)
                            },
                            onReveal: {
                                NSWorkspace.shared.open(URL(fileURLWithPath: rule.macPath))
                            },
                            onRemove: {
                                _ = model.removeFolderSyncRule(id: rule.id)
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

    private var mountButton: some View {
        Button {
            model.toggleStorageMount()
        } label: {
            HStack(spacing: 5) {
                if model.isStorageBusy {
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
        .disabled(!model.isGattConnected || model.isStorageBusy)
        .opacity(model.isGattConnected ? 1 : 0.4)
        .help(mounted
            ? (model.deviceName.map { "Unmount \($0) storage" } ?? "Unmount Android storage")
            : (model.deviceName.map { "Mount \($0) storage in Finder" } ?? "Mount Android storage in Finder"))
        .accessibilityLabel(mounted
            ? (model.deviceName.map { "Unmount \($0) storage" } ?? "Unmount Android storage")
            : (model.deviceName.map { "Mount \($0) storage in Finder" } ?? "Mount Android storage in Finder"))
    }

    private var revealButton: some View {
        Button {
            guard let path = model.storageMountPath else { return }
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
        .accessibilityLabel(model.deviceName.map { "Show \($0) storage in Finder" } ?? "Show Android storage in Finder")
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
        .accessibilityLabel(model.deviceName.map { "Refresh \($0) capacity" } ?? "Refresh Android capacity")
    }

    // MARK: - Formatting

    /// Finder's Folder colour is a name in global preferences (`Blue`, `Purple`,
    /// `Yellow`, …) and `Other` for a custom colour. The names map to the colours
    /// Finder actually paints its folder icons with, so the mount button follows
    /// the Folder colour setting instead of the text-highlight accent.
    private static let folderTintColors: [String: NSColor] = [
        "blue": NSColor(srgbRed: 0.21, green: 0.51, blue: 0.94, alpha: 1),
        "purple": NSColor(srgbRed: 0.77, green: 0.36, blue: 0.79, alpha: 1),
        "pink": NSColor(srgbRed: 0.94, green: 0.31, blue: 0.60, alpha: 1),
        "red": NSColor(srgbRed: 0.94, green: 0.32, blue: 0.34, alpha: 1),
        "orange": NSColor(srgbRed: 0.94, green: 0.53, blue: 0.23, alpha: 1),
        "yellow": NSColor(srgbRed: 0.94, green: 0.75, blue: 0.25, alpha: 1),
        "green": NSColor(srgbRed: 0.36, green: 0.79, blue: 0.19, alpha: 1),
        "graphite": NSColor(srgbRed: 0.61, green: 0.61, blue: 0.61, alpha: 1)
    ]

    private static func readFinderFolderTint() -> Color {
        if let name = UserDefaults.standard.string(forKey: "AppleIconAppearanceTintColor")?.lowercased(),
           let tint = folderTintColors[name] {
            return Color(nsColor: tint)
        }
        // `Other` keeps the custom colour outside the global domain, so fall back
        // to the icon Finder draws for that colour.
        return folderIconTint().map(Color.init(nsColor:)) ?? Color(nsColor: .controlAccentColor)
    }

    private static func folderIconTint() -> NSColor? {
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

    private static let relativeSyncFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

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

    /// Compact rate for the pill: "12.3M", "840K", "—" before the first big copy.
    private static func rate(_ bytesPerSecond: Double?) -> String {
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
    private static func rateLong(_ bytesPerSecond: Double?) -> String {
        guard let bytesPerSecond else { return "—" }
        if bytesPerSecond >= 1_000_000 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
        }
        return String(format: "%.0f KB/s", bytesPerSecond / 1_000)
    }
}

/// Storage card face while rclone transfers run over the headless server.
/// Percent is unknowable here, rclone owns the totals, so the morph shows
/// bytes moved this session and the live rate instead.
struct HeadlessSyncCard: View {
    let bytes: Int64
    let folder: String?
    /// True when the phone sent the file, so data moved phone to Mac.
    let download: Bool
    let rate: Double?
    let isDone: Bool
    let url: String?
    let isBusy: Bool
    var statusText: String?
    var tintOverride: Color?
    var actionTitle: String = "Stop"
    var isBidirectional: Bool = false
    let onStop: () -> Void

    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tint: Color { tintOverride ?? (isDone ? .green : .teal) }
    private var folderText: String { folder ?? "/sdcard" }
    private var fromText: String { download ? folderText : "This Mac" }
    private var toText: String { download ? "This Mac" : folderText }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Text(statusText ?? (isDone ? "Done" : Self.bytes(bytes)))
                    .font(.system(size: statusText == nil ? 22 : 16, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: bytes)
                Spacer(minLength: 8)
                stopButton
            }
            subtitleRow
            if isDone {
                Capsule().fill(tint).frame(height: 5)
            } else {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
            }
            footerRow
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var stopButton: some View {
        Button(action: onStop) {
            HStack(spacing: 5) {
                Image(systemName: actionTitle == "Stop" ? "eject.fill" : "xmark")
                Text(actionTitle).lineLimit(1)
            }
            .font(.system(size: 10.5, weight: .semibold))
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .contentShape(Capsule())
            .liquidGlass(tint: tint, tintOpacity: 0.55, interactive: true, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .help(actionTitle == "Stop" ? "Stop the headless server" : "Dismiss sync banner")
        .accessibilityLabel(actionTitle == "Stop" ? "Stop headless sync" : "Dismiss sync banner")
    }

    /// Full width row under the header showing source, direction, and target.
    private var subtitleRow: some View {
        HStack(spacing: 6) {
            Text(fromText).lineLimit(1)
            Image(systemName: isBidirectional ? "arrow.left.arrow.right" : "arrow.right")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(tint.opacity(0.85))
            Text(toText).lineLimit(1)
            Spacer(minLength: 6)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(fromText), \(isBidirectional ? "Two-way sync" : (download ? "Phone to Mac" : "Mac to Phone")), \(toText)"))
    }

    private var footerRow: some View {
        HStack(spacing: 6) {
            if statusText == nil || rate != nil {
                HStack(spacing: 4) {
                    Image(systemName: download ? "arrow.down" : "arrow.up")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(tint.opacity(0.9))
                    Text(rateText)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(tint.opacity(0.9))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .padding(.horizontal, 7)
                .frame(height: 20)
                .liquidGlass(tint: nil, in: Capsule())
                .help("Current transfer speed")
            }
            Spacer(minLength: 0)
            if url != nil {
                Text("Headless")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                copyButton
            }
        }
    }

    private var rateText: String {
        guard !isDone, let rate else { return "0 B/s" }
        return "\(Self.formatter.string(fromByteCount: Int64(rate)))/s"
    }

    private var copyButton: some View {
        Button {
            guard let url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url, forType: .string)
            copied = true
        } label: {
            Image(systemName: copied ? "checkmark" : "link")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Circle())
                .liquidGlass(tint: copied ? .green : nil, tintOpacity: 0.3, interactive: true, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(url == nil)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
        .help("Copy the WebDAV URL")
        .accessibilityLabel("Copy the WebDAV URL")
    }

    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useMB, .useGB]
        return formatter
    }()

    private static func bytes(_ value: Int64) -> String {
        formatter.string(fromByteCount: value)
    }
}

struct FolderSyncRow: View {
    let rule: FolderSyncRule
    let isSyncing: Bool
    let canSync: Bool
    let onRun: () -> Void
    let onPreview: () -> Void
    let onTogglePause: () -> Void
    let onReveal: () -> Void
    let onRemove: () -> Void

    private var effectiveStatus: FolderSyncRule.Status {
        rule.effectiveStatus(isSyncing: isSyncing)
    }

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private var statusText: String {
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

struct FolderSyncBatchCard: View {
    let batch: FolderSyncBatch
    let onAction: () -> Void

    private var tint: Color { Color(nsColor: batch.overallStatus.nsColor) }

    private var progressValue: Double {
        guard !batch.items.isEmpty else { return 0 }
        return Double(batch.completedCount) / Double(batch.items.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(batch.title)
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button(action: onAction) {
                    HStack(spacing: 5) {
                        Image(systemName: batch.isRunning ? "stop.fill" : "xmark")
                        Text(batch.isRunning ? "Stop" : "Dismiss").lineLimit(1)
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .contentShape(Capsule())
                    .liquidGlass(tint: tint, tintOpacity: 0.55, interactive: true, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(batch.isRunning ? "Stop folder sync" : "Dismiss folder sync")
            }

            if batch.items.count == 1, let only = batch.items.first {
                HStack(spacing: 6) {
                    Image(systemName: only.mode.symbolName)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(tint)
                    Text(only.detail)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(only.status == .error ? Color.red : .secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
            }

            if batch.isRunning && batch.items.count == 1 {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
            } else {
                ProgressView(value: progressValue)
                    .progressViewStyle(.linear)
                    .tint(tint)
                    .controlSize(.small)
            }

            if batch.items.count > 1 {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(batch.items) { item in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color(nsColor: item.status.nsColor))
                                .frame(width: 6, height: 6)
                            Text(item.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            Text(item.detail)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(item.status == .error ? Color.red : .secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
