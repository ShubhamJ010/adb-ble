import SwiftUI

/// The whole mirror window: a glass frame with the phone picture inside.
/// No chrome — closing is ⌘Esc, starting is automatic on open.
struct MirrorWindowView: View {
    @Bindable var session: MirrorSession
    @Bindable var model: AppModel
    @Bindable var panelState: MirrorPanelState
    var pocketSide: MirrorPanelController.SnapSide = .right
    /// Unrotated phone-content size while pocketed.
    var pocketPhoneSize: CGSize? = nil
    /// App package remembered by the pocket wedge, kept visible after
    /// hard-release clears the live session until the mirror is unpocketed.
    var pocketedPackage: String? = nil
    var onExitSingleApp: (() -> Void)? = nil
    var quickSettingsActions: MirrorQuickSettingsActions = .init()
    var pocketActions: MirrorPocketActions = .init()
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.appearsActive) var appearsActive
    var isFlipBlurred: Bool {
        !reduceMotion && session.isRotating
    }

    var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
    }

    var pocketRotatedSize: CGSize? {
        guard let size = pocketPhoneSize else { return nil }
        let radians = MirrorPanelController.pocketAngleDegrees * .pi / 180
        return CGSize(
            width: size.width * cos(radians) + size.height * sin(radians),
            height: size.width * sin(radians) + size.height * cos(radians)
        )
    }

    /// Settled pocket panel width: the screen-edge mirror slice plus the
    /// inward margin that holds the edge-attached Apps tab.
    var pocketPanelWidth: CGFloat {
        MirrorPanelController.pocketPeekWidth + MirrorPanelController.pocketEdgeTabReach
    }

    /// Horizontal shift aligning the rotated phone so its visible slice stays
    /// glued to the screen edge while the inward edge-tab margin stays clear.
    var pocketClippedOffsetX: CGFloat {
        guard let rotW = pocketRotatedSize?.width else { return 0 }
        let reach = MirrorPanelController.pocketEdgeTabReach
        let shift = (rotW - MirrorPanelController.pocketPeekWidth + reach) / 2
        return pocketSide == .right ? shift : -shift
    }

    /// Center of the tab seated on the wedge's rounded top corner, in the
    /// pocket panel's flipped (top-left origin) coordinates.
    var pocketEdgeTabAnchor: CGPoint? {
        guard model.device.isMirrorPocketed, let phoneSize = pocketPhoneSize else { return nil }
        return MirrorPanelController.pocketEdgeTabCenterLocal(
            phoneSize: phoneSize,
            side: pocketSide,
            panelWidth: pocketPanelWidth
        )
    }

    var videoShape: RoundedRectangle {
        // Concentric with the outer 22pt frame at 8pt padding (22 - 8).
        RoundedRectangle(cornerRadius: 14, style: .continuous)
    }

    var body: some View {
        let theme = model.device.phoneTheme
        let frameTint = theme?.adaptivePrimary(for: colorScheme) ?? .teal
        let secondaryTint = theme?.secondaryColor ?? frameTint
        let rimHighlight = colorScheme == .dark
            ? (theme?.primaryContainerColor ?? frameTint)
            : frameTint

        let isPocketed = model.device.isMirrorPocketed
        let activePackage = session.singleAppPackage ?? session.requestedSingleAppPackage
            ?? (isPocketed ? pocketedPackage : nil)
        let isPocketFocused = isPocketed && appearsActive
        let isQuickSettingsVisible = panelState.isQuickSettingsOpen && !isPocketed

        return ZStack {
            VStack(spacing: 0) {
                if let activePackage, !isPocketed {
                    SingleAppStatusBar(
                        title: model.appList.appLabel(forPackage: activePackage),
                        topEdgeColor: session.topEdgeColor,
                        onExitSingleApp: onExitSingleApp
                    )
                    .frame(height: MirrorPanelController.singleAppStatusBarHeight)
                }
                MirrorVideoCanvas(
                    session: session,
                    roundCorners: activePackage == nil || isPocketed,
                    isPaused: isPocketed || activeOverlay != nil
                )
            }
            .clipShape(videoShape)
            .scaleEffect(isFlipBlurred ? 1.03 : 1.0)
                .blur(radius: isFlipBlurred ? 20 : 0)
                .overlay {
                    if isFlipBlurred {
                        videoShape
                            .fill(.ultraThinMaterial)
                            .opacity(0.28)
                            .transition(.opacity)
                    }
                }
                .animation(
                    reduceMotion ? nil : .easeOut(duration: isFlipBlurred ? 0.12 : 0.24),
                    value: isFlipBlurred
                )

            if let overlay = activeOverlay {
                MirrorStateOverlay(
                    state: overlay,
                    tint: frameTint,
                    typedCount: session.lockedTypedCount,
                    hoverToWake: model.settings.isMirrorHoverFocusEnabled,
                    iconEpoch: model.appList.iconCacheEpoch
                )
                .clipShape(videoShape)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            GeometryReader { geo in
                let isLandscape = geo.size.width > geo.size.height
                let sheetHeight = isLandscape
                    ? min(geo.size.height - 12, max(164, geo.size.height * 0.62))
                    : geo.size.height * 0.60
                if isQuickSettingsVisible {
                    ZStack(alignment: .bottom) {
                        Color.black.opacity(0.30)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                quickSettingsActions.onClose()
                            }
                            .transition(.opacity)

                        MirrorQuickSettingsSheet(
                            model: model,
                            state: panelState,
                            accentTint: frameTint,
                            isSingleAppMode: activePackage != nil,
                            isLandscape: isLandscape,
                            actions: quickSettingsActions
                        )
                        .frame(height: sheetHeight)
                        .padding(.horizontal, isLandscape ? 8 : 6)
                        .padding(.bottom, 6)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .move(edge: .bottom).combined(with: .opacity)
                        )
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            }
            .clipShape(videoShape)
            .allowsHitTesting(isQuickSettingsVisible)
            .zIndex(2)
        }
        .animation(
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86),
            value: isQuickSettingsVisible
        )
        .overlay(
            videoShape.strokeBorder(
                isPocketed
                    ? Color.clear
                    : (appearsActive ? frameTint : secondaryTint).opacity(appearsActive ? 0.45 : 0.16),
                lineWidth: 0.75
            )
        )
        .animation(.easeOut(duration: 0.18), value: activeOverlay)
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            shape.fill(
                (isPocketed ? (isPocketFocused ? frameTint : secondaryTint) : (appearsActive ? frameTint : secondaryTint))
                    .opacity(isPocketed ? (isPocketFocused ? 0.14 : 0.09) : (appearsActive ? 0.16 : 0.09))
            )
        }
        .liquidGlass(
            tint: isPocketed
                ? (isPocketFocused ? frameTint : secondaryTint)
                : (appearsActive ? frameTint : secondaryTint),
            tintOpacity: isPocketed
                ? (isPocketFocused ? 0.34 : 0.18)
                : (appearsActive ? 0.28 : 0.14),
            clear: false,
            in: shape
        )
        .overlay {
            if isPocketed {
                shape
                    .inset(by: 0.5)
                    .strokeBorder(
                        (isPocketFocused ? rimHighlight : secondaryTint).opacity(isPocketFocused ? 0.58 : 0.30),
                        lineWidth: isPocketFocused ? 1.0 : 0.75
                    )
            } else {
                shape.strokeBorder(Color.black.opacity(0.28), lineWidth: 1)
            }
        }
        .overlay {
            if !isPocketed {
                shape
                    .inset(by: 0.75)
                    .strokeBorder(
                        (appearsActive ? rimHighlight : secondaryTint).opacity(appearsActive ? 0.65 : 0.28),
                        lineWidth: appearsActive ? 1.25 : 0.75
                    )
            }
        }
        .overlay(
            MirrorMicGlowOverlay(
                isActive: session.isMicActive,
                level: session.micLevel,
                appearsActive: appearsActive,
                shape: shape
            )
        )
        .overlay(alignment: pocketSide == .right ? .topLeading : .topTrailing) {
            if isPocketed, model.device.isAudioOnlyActive {
                Image(systemName: "headphones")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(frameTint)
                    .frame(width: 22, height: 22)
                    .liquidGlass(tint: frameTint, tintOpacity: 0.24, clear: true, in: Circle())
                    .rotationEffect(.degrees(
                        pocketSide == .right
                            ? MirrorPanelController.pocketAngleDegrees
                            : -MirrorPanelController.pocketAngleDegrees
                    ))
                    .padding(.top, 8)
                    .padding(pocketSide == .right ? .leading : .trailing, 8)
                    .allowsHitTesting(false)
            } else if isPocketed, let activePackage {
                NotifAppIcon(
                    hash: CborCodec.appHash16(activePackage),
                    label: model.appList.appLabel(forPackage: activePackage),
                    epoch: model.appList.iconCacheEpoch,
                    size: 22
                )
                .rotationEffect(.degrees(
                    pocketSide == .right
                        ? MirrorPanelController.pocketAngleDegrees
                        : -MirrorPanelController.pocketAngleDegrees
                ))
                .padding(.top, 8)
                .padding(pocketSide == .right ? .leading : .trailing, 8)
                .allowsHitTesting(false)
            }
        }
        // Clip everything (glass backdrop included) to the rounded frame:
        // the window alpha becomes the rounded shape, so the panel shadow
        // follows the curve instead of outlining a square.
        .clipShape(shape)
        .frame(
            width: isPocketed ? pocketPhoneSize?.width : nil,
            height: isPocketed ? pocketPhoneSize?.height : nil
        )
        .frame(
            maxWidth: isPocketed ? nil : .infinity,
            maxHeight: isPocketed ? nil : .infinity
        )
        .rotationEffect(.degrees(
            isPocketed
                ? (pocketSide == .right
                    ? -MirrorPanelController.pocketAngleDegrees
                    : MirrorPanelController.pocketAngleDegrees)
                : 0
        ))
        .frame(
            width: isPocketed ? pocketRotatedSize?.width : nil,
            height: isPocketed ? pocketRotatedSize?.height : nil
        )
        .offset(x: isPocketed ? pocketClippedOffsetX : 0)
        .frame(
            width: isPocketed ? pocketPanelWidth : nil,
            height: isPocketed ? pocketRotatedSize?.height : nil
        )
        .frame(maxWidth: isPocketed ? nil : .infinity, maxHeight: isPocketed ? nil : .infinity)
        .overlay {
            if let anchor = pocketEdgeTabAnchor {
                GeometryReader { _ in
                    MirrorPocketEdgeTab(
                        model: model,
                        state: panelState,
                        side: pocketSide,
                        anchor: anchor,
                        actions: pocketActions
                    )
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: appearsActive)
        .accessibilityLabel("Phone mirror")
    }

    var activeOverlay: MirrorOverlayState? {
        if model.device.isMirrorPocketed { return nil }
        if session.phase != .live || session.latestFrame == nil {
            let pkg = session.singleAppPackage ?? session.requestedSingleAppPackage
            let title = pkg.map { model.appList.appLabel(forPackage: $0) } ?? "Mirror"
            let subtitle: String
            switch session.phase {
            case .checking: subtitle = "Checking connection…"
            case .starting: subtitle = pkg != nil ? "Opening app…" : "Starting mirror…"
            case .live: subtitle = "Waiting for video…"
            default: subtitle = "Connecting…"
            }
            return .loading(title: title, subtitle: subtitle, package: pkg)
        }
        if model.link.isGattConnected && model.notifications.phoneScreenStateKnown && !model.notifications.isPhoneScreenOn {
            return .asleep
        }
        if model.link.isGattConnected && model.notifications.isPhoneLocked && session.isBlackFrame {
            return .lockedPin
        }
        if session.isBlackFrame {
            return .privateScreen
        }
        return nil
    }
}
