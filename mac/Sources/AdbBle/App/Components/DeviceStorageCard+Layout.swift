import AppKit
import SwiftUI

extension DeviceStorageCard {
    var mounted: Bool { model.storage.isStorageMounted }
    var info: PhoneFs.DeviceInfo? { model.storage.storageInfo }
    var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }
    /// The mount section borrows Finder's Folder colour: buttons read darker,
    /// text reads lighter, so the accent stays legible on the dark card.
    var accentDeep: Color { Self.shade(finderFolderTint, toward: .black, by: 0.34) }
    var accentLight: Color { Self.shade(finderFolderTint, toward: .white, by: 0.44) }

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
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: model.storage.isStorageBusy)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            finderFolderTint = Self.readFinderFolderTint()
        }
        .task(id: mounted) {
            // Mounting already read the facts; this covers a failed first read.
            guard mounted, model.storage.storageInfoAt == nil else { return }
            await model.storage.refreshStorageInfo()
        }
    }

    // MARK: - Surface

    /// Neutral card fill matching the cards above, with a soft accent glow
    /// under the pointer behind the clear glass surface.
    var cardBackground: some View {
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

    func trackHover(_ phase: HoverPhase) {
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

    static func shade(_ color: Color, toward target: NSColor, by amount: CGFloat) -> Color {
        // Catalog colours cannot be blended; pin both to sRGB first or the
        // blend silently fails and the button keeps the plain accent.
        guard let base = NSColor(color).usingColorSpace(.sRGB),
              let other = target.usingColorSpace(.sRGB) else { return color }
        return Color(nsColor: base.blended(withFraction: amount, of: other) ?? base)
    }

    // MARK: - Capacity

    var capacity: some View {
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

    var freeText: String {
        guard let free = info?.free else { return "—" }
        return Self.bytes(free)
    }

    var totalText: String {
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
    enum FooterPill {
        case speed
        case ram
        case items
    }

    /// Symbol-only stat strip plus refresh: Wi-Fi peak, RAM, root entry count.
    var footer: some View {
        HStack(spacing: 6) {
            speedPill
                .layoutPriority(expandedPill == .speed ? 1 : 0)
            if let used = info?.ramUsed, let total = info?.ram {
                factPill(.ram, "memorychip",
                         value: "\(Self.gigabytes(used))/\(Self.gigabytes(total)) GB",
                         help: "Memory in use")
                    .layoutPriority(expandedPill == .ram ? 1 : 0)
            }
            if let items = model.storage.storageRootItems {
                factPill(.items, "folder",
                         value: items == 1 ? "1 item" : "\(items) items",
                         help: "Items in /sdcard")
                    .layoutPriority(expandedPill == .items ? 1 : 0)
            }
            Spacer(minLength: 0)
            if let at = model.storage.storageInfoAt {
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

    func factPill(_ pill: FooterPill, _ symbol: String, value: String, help: String) -> some View {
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
    var speedPill: some View {
        Text("↓\(Self.rate(model.storage.storagePeakDown))  ↑\(Self.rate(model.storage.storagePeakUp))")
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(accentLight.opacity(0.9))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: expandedPill == .speed, vertical: false)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .liquidGlass(tint: nil, in: Capsule())
            .help("Best WebDAV speed on this Wi-Fi · \(Self.rateLong(model.storage.storagePeakDown)) down · \(Self.rateLong(model.storage.storagePeakUp)) up")
            .onHover { hover(in: .speed, $0) }
    }

    /// Only the pill under the pointer expands; leaving it must not clear a pill
    /// that another hover already claimed.
    func hover(in pill: FooterPill, _ inside: Bool) {
        if inside {
            expandedPill = pill
        } else if expandedPill == pill {
            expandedPill = nil
        }
    }

    // MARK: - Glass buttons

    var compactMountButton: some View {
        HStack(spacing: 10) {
            LiquidGlassCircleSymbolBadge(
                systemImage: "externaldrive.fill",
                tint: finderFolderTint,
                size: 36,
                symbolSize: 16,
                tintOpacity: model.storage.isStorageBusy ? 0.36 : 0.24,
                isPulsing: model.storage.isStorageBusy,
                trigger: model.storage.isStorageBusy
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
                model.storage.toggleStorageMount()
            } label: {
                HStack(spacing: 5) {
                    if model.storage.isStorageBusy {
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
                    tintOpacity: model.storage.isStorageBusy ? 0.85 : 0.60,
                    interactive: true,
                    in: Capsule()
                )
                .liquidGlassID("storageMount", in: glass)
                .shadow(
                    color: accentDeep.opacity(model.storage.isStorageBusy ? 0.5 : 0.28),
                    radius: model.storage.isStorageBusy ? 8 : 4,
                    y: 2
                )
            }
            .buttonStyle(.plain)
            .disabled(!model.link.isGattConnected || model.storage.isStorageBusy)
            .opacity(model.link.isGattConnected ? 1 : 0.4)
            .help(model.device.deviceName.map { "Mount \($0) storage in Finder" } ?? "Mount Android storage in Finder")
            .accessibilityLabel(model.device.deviceName.map { "Mount \($0) storage in Finder" } ?? "Mount Android storage in Finder")
        }
        .padding(.horizontal, 10)
    }

}
