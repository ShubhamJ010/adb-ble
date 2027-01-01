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
    var pocketTabActions: MirrorPocketTabActions = .init()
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

    var pocketRotationDegrees: CGFloat {
        pocketSide == .right
            ? -MirrorPanelController.pocketAngleDegrees
            : MirrorPanelController.pocketAngleDegrees
    }

    /// Horizontal shift aligning the inner edge of the rotated bounding box
    /// with the inner edge of the `pocketPeekWidth`-wide clipped window.
    var pocketClippedOffsetX: CGFloat {
        guard let rotW = pocketRotatedSize?.width else { return 0 }
        let shift = (rotW - MirrorPanelController.pocketWindowWidth) / 2
        let overhang = MirrorPanelController.pocketTabOverhang
        return pocketSide == .right ? shift + overhang : -shift - overhang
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

        return Group {
            if isPocketed {
                pocketBody(
                    frameTint: frameTint,
                    secondaryTint: secondaryTint,
                    rimHighlight: rimHighlight,
                    activePackage: activePackage,
                    isPocketFocused: isPocketFocused)
            } else {
                uprightBody(
                    frameTint: frameTint,
                    secondaryTint: secondaryTint,
                    rimHighlight: rimHighlight,
                    activePackage: activePackage)
            }
        }
        .accessibilityLabel("Phone mirror")
    }

    // MARK: - Upright

    @ViewBuilder
    private func uprightBody(
        frameTint: Color,
        secondaryTint: Color,
        rimHighlight: Color,
        activePackage: String?
    ) -> some View {
        let isQuickSettingsVisible = panelState.isQuickSettingsOpen
        ZStack {
            uprightVideo(frameTint: frameTint, activePackage: activePackage)
            quickSettingsLayer(frameTint: frameTint, activePackage: activePackage)
        }
        .animation(
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86),
            value: isQuickSettingsVisible
        )
        .overlay(
            videoShape.strokeBorder(
                (appearsActive ? frameTint : secondaryTint).opacity(appearsActive ? 0.45 : 0.16),
                lineWidth: 0.75
            )
        )
        .animation(.easeOut(duration: 0.18), value: activeOverlay)
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            shape.fill(
                (appearsActive ? frameTint : secondaryTint)
                    .opacity(appearsActive ? 0.16 : 0.09)
            )
        }
        .liquidGlass(
            tint: appearsActive ? frameTint : secondaryTint,
            tintOpacity: appearsActive ? 0.28 : 0.14,
            clear: false,
            in: shape
        )
        .overlay {
            shape.strokeBorder(Color.black.opacity(0.28), lineWidth: 1)
        }
        .overlay {
            shape
                .inset(by: 0.75)
                .strokeBorder(
                    (appearsActive ? rimHighlight : secondaryTint).opacity(appearsActive ? 0.65 : 0.28),
                    lineWidth: appearsActive ? 1.25 : 0.75
                )
        }
        .overlay(
            MirrorMicGlowOverlay(
                isActive: session.isMicActive,
                level: session.micLevel,
                appearsActive: appearsActive,
                shape: shape
            )
        )
        .clipShape(shape)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: appearsActive)
    }

    @ViewBuilder
    private func uprightVideo(frameTint: Color, activePackage: String?) -> some View {
        VStack(spacing: 0) {
            if let activePackage {
                SingleAppStatusBar(
                    title: model.appList.appLabel(forPackage: activePackage),
                    topEdgeColor: session.topEdgeColor,
                    onExitSingleApp: onExitSingleApp
                )
                .frame(height: MirrorPanelController.singleAppStatusBarHeight)
            }
            MirrorVideoCanvas(
                session: session,
                roundCorners: activePackage == nil,
                isPaused: activeOverlay != nil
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
        .overlay {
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
        }
    }

    @ViewBuilder
    private func quickSettingsLayer(frameTint: Color, activePackage: String?) -> some View {
        let isQuickSettingsVisible = panelState.isQuickSettingsOpen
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

    // MARK: - Pocket

    @ViewBuilder
    private func pocketBody(
        frameTint: Color,
        secondaryTint: Color,
        rimHighlight: Color,
        activePackage: String?,
        isPocketFocused: Bool
    ) -> some View {
        let tint = isPocketFocused ? frameTint : secondaryTint
        let glassOpacity = isPocketFocused ? 0.34 : 0.18
        let windowHeight = pocketRotatedSize?.height ?? 0
        let windowSize = CGSize(width: MirrorPanelController.pocketWindowWidth, height: windowHeight)
        let tabCenter = MirrorPanelController.pocketTabCenter(
            phoneSize: pocketPhoneSize ?? .zero, side: pocketSide)
        let hiddenTabCenter = MirrorPanelController.pocketHiddenTabCenter(
            phoneSize: pocketPhoneSize ?? .zero, side: pocketSide)
        let isRevealed = panelState.isPocketTabRevealed

        ZStack {
            if #available(macOS 26.0, *) {
                MirrorPocketGlassLayer(
                    model: model,
                    windowSize: windowSize,
                    slabShape: pocketSlabShape(windowSize: windowSize),
                    tint: tint,
                    tintOpacity: glassOpacity,
                    tabCenter: tabCenter,
                    hiddenTabCenter: hiddenTabCenter,
                    isRevealed: isRevealed,
                    side: pocketSide,
                    actions: pocketTabActions)
            } else {
                pocketFallbackTab(tint: tint, tabCenter: tabCenter, isRevealed: isRevealed)
            }
            pocketContent(
                frameTint: frameTint,
                secondaryTint: secondaryTint,
                rimHighlight: rimHighlight,
                activePackage: activePackage,
                isPocketFocused: isPocketFocused,
                fallbackGlassOpacity: glassOpacity)
                .allowsHitTesting(false)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: appearsActive)
    }

    @ViewBuilder
    private func pocketContent(
        frameTint: Color,
        secondaryTint: Color,
        rimHighlight: Color,
        activePackage: String?,
        isPocketFocused: Bool,
        fallbackGlassOpacity: Double
    ) -> some View {
        let tint = isPocketFocused ? frameTint : secondaryTint
        let size = pocketPhoneSize ?? .zero
        let rotated = pocketRotatedSize ?? .zero
        ZStack {
            MirrorVideoCanvas(session: session, roundCorners: true, isPaused: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            shape.fill(tint.opacity(isPocketFocused ? 0.14 : 0.09))
        }
        .modifier(PocketFallbackGlass(
            tint: tint,
            tintOpacity: fallbackGlassOpacity,
            shape: shape))
        .overlay {
            shape
                .inset(by: 0.5)
                .strokeBorder(
                    (isPocketFocused ? rimHighlight : secondaryTint).opacity(isPocketFocused ? 0.58 : 0.30),
                    lineWidth: isPocketFocused ? 1.0 : 0.75
                )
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
            if model.device.isAudioOnlyActive {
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
            } else if let activePackage {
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
        .clipShape(shape)
        .frame(width: size.width, height: size.height)
        .rotationEffect(.degrees(pocketRotationDegrees))
        .frame(width: rotated.width, height: rotated.height)
        .offset(x: pocketClippedOffsetX)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func pocketSlabShape(windowSize: CGSize) -> PocketSlabShape {
        let phoneSize = pocketPhoneSize ?? .zero
        let rotW = pocketRotatedSize?.width ?? 0
        let peek = MirrorPanelController.pocketPeekWidth
        let shift = pocketSide == .right ? (rotW - peek) / 2 : -(rotW - peek) / 2
        let overhang = pocketSide == .right ? MirrorPanelController.pocketTabOverhang : 0
        return PocketSlabShape(
            phoneSize: phoneSize,
            rotationDegrees: pocketRotationDegrees,
            center: CGPoint(x: peek / 2 + shift + overhang, y: windowSize.height / 2),
            cornerRadius: 22)
    }

    /// macOS < 26 keeps the previous upright-tab reveal (no glass container).
    private func pocketFallbackTab(
        tint: Color,
        tabCenter: CGPoint,
        isRevealed: Bool
    ) -> some View {
        MirrorPocketTabButton(model: model, side: pocketSide, actions: pocketTabActions)
            .liquidGlass(tint: tint, tintOpacity: 0.22, interactive: true, clear: false, in: Circle())
            .shadow(color: tint.opacity(isRevealed ? 0.26 : 0.12), radius: isRevealed ? 6 : 3, y: 1)
            .scaleEffect(isRevealed ? 1.0 : 0.42, anchor: .bottom)
            .offset(y: isRevealed ? 0 : 18)
            .opacity(isRevealed ? 1.0 : 0.0)
            .allowsHitTesting(isRevealed)
            .animation(
                reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.72),
                value: isRevealed
            )
            .position(tabCenter)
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

/// Legacy material glass for the mirror slab on macOS < 26 only; on 26+ the
/// slab glass lives in `MirrorPocketGlassLayer` so it can merge with the tab.
private struct PocketFallbackGlass: ViewModifier {
    let tint: Color
    let tintOpacity: Double
    let shape: RoundedRectangle

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
        } else {
            content.liquidGlass(tint: tint, tintOpacity: tintOpacity, clear: false, in: shape)
        }
    }
}
