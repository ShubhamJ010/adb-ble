import AppKit
import SwiftUI

@MainActor
extension AppDelegate {
    func applyStatusItem() {
        guard let button = statusItem?.button else { return }
        updateSoundProfileNotice()

        if let notice = activeSoundNotice {
            stopSymbolAnimation()
            let config = NSImage.SymbolConfiguration(paletteColors: [notice.tint])
            let image = NSImage(
                systemSymbolName: notice.symbol,
                accessibilityDescription: notice.title
            )?.withSymbolConfiguration(config)
            image?.isTemplate = false
            button.image = image
            button.appearsDisabled = false
            button.imagePosition = .imageLeading
            button.attributedTitle = NSAttributedString(
                string: notice.title,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                    .baselineOffset: 0.5,
                    .foregroundColor: notice.tint,
                ]
            )
            updateProfileBadgeOverlay(on: button, badge: nil)
            return
        }

        let style = MenuBarIconStyle.resolve(for: model)
        let image = staticImage(for: style)

        if let motion = MenuBarIconStyle.motion(for: model),
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            startSymbolAnimation(
                key: "\(motion.rawValue):\(style.symbol)",
                frames: animationFrames(for: motion, symbol: style.symbol),
                fallback: image,
                on: button
            )
        } else {
            stopSymbolAnimation()
            button.image = image
        }

        button.appearsDisabled = style.dimmed

        let showActivePill = isStatusTitleHiddenForFlight && style.title != nil
        // Keep `button.image`, `imagePosition`, and `statusItem.length` untouched while
        // the panel is open; only flip the title foreground to `.clear` so AppKit never
        // re-lays out or runs an SF Symbol transition (which tears the icon/digits).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        statusItem?.length = NSStatusItem.variableLength
        button.imagePosition = .imageLeading
        if !showActivePill {
            updateStatusActivePill(on: button, show: false)
        }
        if let title = style.title {
            let baseFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            let menuFont = baseFont.fontDescriptor.withDesign(.rounded)
                .flatMap { NSFont(descriptor: $0, size: 11) } ?? baseFont
            var attrs: [NSAttributedString.Key: Any] = [
                .font: menuFont,
                .baselineOffset: 0.5,
            ]
            if showActivePill {
                attrs[.foregroundColor] = NSColor.clear
            } else if let tint = style.tintColor {
                attrs[.foregroundColor] = tint
            }
            let paddedTitle = style.profileBadge != nil ? "\u{00A0}\u{00A0}" + title : title
            button.attributedTitle = NSAttributedString(string: paddedTitle, attributes: attrs)
        } else {
            button.attributedTitle = NSAttributedString()
        }
        CATransaction.commit()

        // Deferred one turn so the status item has laid out the badge/pill rects.
        let profileBadge = style.profileBadge
        DispatchQueue.main.async { [weak self, weak button] in
            if let button {
                self?.updateStatusActivePill(on: button, show: showActivePill)
            }
            self?.updateProfileBadgeOverlay(on: button, badge: profileBadge)
        }
    }

    /// Keeps a subtle translucent rounded capsule behind the status item while
    /// the panel is open, matching macOS Control Center / active menu bar pills.
    func updateStatusActivePill(on button: NSStatusBarButton, show: Bool) {
        guard show else {
            statusActivePillView?.removeFromSuperview()
            statusActivePillView = nil
            statusActiveChevronView?.removeFromSuperview()
            statusActiveChevronView = nil
            statusFlightRevealProgress = 1
            return
        }
        let pill: NSView
        if let existing = statusActivePillView {
            pill = existing
        } else {
            let v = PassthroughView()
            v.wantsLayer = true
            v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
            v.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
            v.layer?.borderWidth = 0.5
            v.layer?.cornerRadius = 11
            if #available(macOS 10.15, *) {
                v.layer?.cornerCurve = .continuous
            }
            button.addSubview(v, positioned: .below, relativeTo: nil)
            statusActivePillView = v
            pill = v
        }
        let bounds = button.bounds
        let pillHeight = min(22, max(18, bounds.height - 2))
        let pillFrame = NSRect(
            x: 1,
            y: (bounds.height - pillHeight) / 2,
            width: max(0, bounds.width - 2),
            height: pillHeight
        )
        pill.frame = pillFrame
        pill.layer?.cornerRadius = pillHeight / 2
        pill.alphaValue = statusFlightRevealProgress

        let chevron: PassthroughImageView
        if let existing = statusActiveChevronView {
            chevron = existing
        } else {
            let iv = PassthroughImageView()
            iv.image = Self.activePillChevronImage()
            iv.imageScaling = .scaleNone
            button.addSubview(iv)
            statusActiveChevronView = iv
            chevron = iv
        }
        let titleRect = button.cell?.titleRect(forBounds: bounds) ?? .zero
        let chevSize = chevron.image?.size ?? NSSize(width: 10, height: 8)
        let cx = titleRect.isEmpty ? bounds.maxX - chevSize.width - 6 : titleRect.midX - chevSize.width / 2
        let cy = (bounds.height - chevSize.height) / 2
        chevron.frame = NSRect(x: cx, y: cy, width: chevSize.width, height: chevSize.height)
        chevron.alphaValue = statusFlightRevealProgress
    }

    func updateSoundProfileNotice() {
        guard model.link.isGattConnected else {
            soundNoticeWork?.cancel()
            soundNoticeWork = nil
            activeSoundNotice = nil
            lastObservedRingerMode = nil
            lastObservedDndOn = nil
            return
        }

        let dnd = model.notifications.isPhoneDndOn
        let ringer = model.device.ringerMode

        var pending: MenuBarIconStyle.SoundNotice?
        if let prevDnd = lastObservedDndOn, prevDnd != dnd {
            if dnd {
                pending = .dnd
            } else if let ringer {
                pending = MenuBarIconStyle.SoundNotice.forRinger(ringer)
            }
        }
        lastObservedDndOn = dnd

        if let ringer {
            if let prevRinger = lastObservedRingerMode, prevRinger != ringer, !dnd {
                pending = MenuBarIconStyle.SoundNotice.forRinger(ringer)
            }
            lastObservedRingerMode = ringer
        }

        if let pending {
            showSoundNotice(pending)
        }
    }

    func showSoundNotice(_ notice: MenuBarIconStyle.SoundNotice) {
        soundNoticeWork?.cancel()
        activeSoundNotice = notice
        let work = DispatchWorkItem { [weak self] in
            self?.soundNoticeWork = nil
            self?.activeSoundNotice = nil
            self?.applyStatusItem()
        }
        soundNoticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
    }

    /// Purple crescent (DND) or orange slashed speaker (Silent) overlapping the
    /// battery glyph's top-right corner. DND always takes precedence. An overlay
    /// subview, so the glyph keeps its template tint and the badge keeps its color.
    func updateProfileBadgeOverlay(
        on button: NSStatusBarButton?,
        badge: MenuBarIconStyle.ProfileBadge?
    ) {
        guard let button else { return }
        guard let badge else {
            dndMoonView?.removeFromSuperview()
            dndMoonView = nil
            return
        }
        let image = Self.profileBadgeImage(for: badge)
        let view = dndMoonView ?? PassthroughImageView()
        view.image = image
        view.imageScaling = .scaleNone
        view.toolTip = badge == .dnd ? "Do Not Disturb on phone" : "Silent mode on phone"
        if view.superview !== button {
            button.addSubview(view)
        }
        dndMoonView = view

        guard let cell = button.cell else { return }
        let rect = cell.imageRect(forBounds: button.bounds)
        let badgeSize = image.size
        // Status buttons are flipped (origin top-left): the glyph's top is
        // rect.minY. Anchor the badge at that corner, lifted above the glyph
        // line and nudged right so it keeps a gap from glyph and digits.
        let y = button.isFlipped
            ? rect.minY - badgeSize.height * 0.65
            : rect.maxY - badgeSize.height * 0.35
        view.frame = NSRect(
            x: rect.maxX - badgeSize.width * 0.05,
            y: y,
            width: badgeSize.width,
            height: badgeSize.height
        )
    }

    // MARK: - Status item loading animation

    func staticImage(for style: MenuBarIconStyle.Style) -> NSImage? {
        var image = NSImage(systemSymbolName: style.symbol, accessibilityDescription: "ADB BLE")
        if let tint = style.tintColor {
            let config = NSImage.SymbolConfiguration(paletteColors: [tint])
            image = image?.withSymbolConfiguration(config)
            image?.isTemplate = false
        } else {
            image?.isTemplate = true
        }
        return image
    }

    func animationFrames(for motion: MenuBarIconStyle.Motion, symbol: String) -> [NSImage] {
        let key = "\(motion.rawValue):\(symbol)"
        if let cached = frameCache[key] { return cached }

        // 4-frame breathing cycle at the 2fps timer below — enough to read
        // as "scanning", 15x fewer replicant redraws than the old 30fps spin.
        let frames: [NSImage] = [0.88, 0.94, 1.0, 0.94].compactMap { scale in
            MenuBarSymbolFrames.scaled(symbol, scale: scale)
        }

        frameCache[key] = frames
        return frames
    }

    func startSymbolAnimation(
        key: String,
        frames: [NSImage],
        fallback: NSImage?,
        on button: NSStatusBarButton
    ) {
        guard !frames.isEmpty else {
            stopSymbolAnimation()
            button.image = fallback
            return
        }
        if animationKey == key, animationTimer != nil { return }

        stopSymbolAnimation()
        animationKey = key
        currentFrames = frames
        animationFrameIndex = 0
        button.image = frames[0]

        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self, weak button] _ in
            guard let self, let button, !self.currentFrames.isEmpty else { return }
            self.animationFrameIndex = (self.animationFrameIndex + 1) % self.currentFrames.count
            button.image = self.currentFrames[self.animationFrameIndex]
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    func stopSymbolAnimation() {
        animationTimer?.invalidate()
        animationTimer = nil
        animationKey = nil
        currentFrames = []
    }

    @objc func togglePopover(_ sender: AnyObject?) {
        toggleMenuBarPane()
    }

    var isMenuBarPanelShown: Bool {
        menuBarPanel?.isVisible == true
    }

    var flightBatteryTint: Color {
        guard let pct = model.device.batteryPct else { return .secondary }
        if model.device.isCharging { return .green }
        if pct <= 10 { return .red }
        if pct <= 20 { return .orange }
        return .primary
    }

    var canFlyBatteryPct: Bool {
        model.link.isGattConnected && model.device.batteryPct != nil && activeSoundNotice == nil && popoverMode == .full && !model.settings.isNotificationsPresented
    }

    /// Same as clicking the menu bar icon: show the pane, or close it when open.
    func toggleMenuBarPane() {
        if isMenuBarPanelShown {
            closePopover()
            return
        }
        if Date().timeIntervalSince(lastCloseTime) < 0.2 {
            return
        }
        wasAutoOpenedPopover = false
        showPopover()
    }

}
