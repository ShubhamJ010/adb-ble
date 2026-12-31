import AppKit
import Carbon.HIToolbox
import SwiftUI

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    static var instance: AppDelegate?

    /// macOS 27.3+ Live Activities owner; nil below 27.3 (custom pills only).
    var liveActivities: AnyObject?

    var statusItem: NSStatusItem?
    /// Transparent file-drop surface over the menu bar icon (ADR-008).
    var statusDropView: StatusDropView?
    /// Experimental Dots-style borderless floating panel replacing `NSPopover`.
    var menuBarPanel: MenuBarPanelController?
    /// Centers the battery glyph + collapse chevron with an active pill highlight while open.
    var isStatusTitleHiddenForFlight = false
    /// Matches the panel reveal so the active pill and flying readout stay phase-locked.
    var statusFlightRevealProgress: CGFloat = 1
    /// Translucent rounded capsule drawn behind the menu bar button while open.
    var statusActivePillView: NSView?
    /// Collapse chevron overlaid inside the invisible title slot while open so
    /// `button.image`, `imagePosition`, and `statusItem.length` never change.
    var statusActiveChevronView: PassthroughImageView?
    var deviceSwitcherPopover: NSPopover?
    let model = AppModel()
    var lastCloseTime: Date = .distantPast
    /// Mirror state, built on first use so a launch without ADB does no scrcpy
    /// lookup at all.
    lazy var mirrorSession = MirrorSession(
        adb: model.adb,
        serial: { [weak model] in
            guard let model, model.device.isAdbConnected else { return nil }
            return model.settings.endpoint?.address
        },
        lowPower: { [weak model] in
            model?.device.isMirrorLowPower ?? false
        },
        screenOff: { [weak model] in
            model?.settings.isMirrorScreenOffEnabled ?? true
        },
        micForwarding: { [weak model] in
            model?.settings.isMirrorMicForwardingEnabled ?? false
        },
        closeAppOnExit: { [weak model] in
            model?.settings.isMirrorCloseAppOnExitEnabled ?? true
        },
        screenshotDirectory: { [weak model] in
            model?.device.mirrorScreenshotDirectory ?? MirrorSession.macScreenshotDirectory()
        },
        screenshotReveal: { [weak model] in
            model?.settings.isMirrorScreenshotRevealEnabled ?? false
        },
        isLocked: { [weak model] in
            model?.notifications.isPhoneLocked ?? false
        },
        phoneClipboard: { [weak model] text in
            model?.clipboard.applyMirrorPhoneClipboard(text)
        },
        onPasteImage: { [weak model] data, mime in
            guard let model else { return false }
            return await model.clipboard.pushImageNow(data, mimeType: mime)
        }
    )

    /// Finder custom icons for APKs (the Quick Look thumbnail only fills a
    /// corner of the document card).
    let apkIcons = ApkIconWatcher()
    /// Floating scrcpy mirror window, allocated on the first mirror open.
    var mirrorPanel: MirrorPanelController?
    /// Spotlight-style clipboard history panel (⌃⌘V), allocated on first use.
    var spotlightClipboard: SpotlightClipboardController?
    /// Current menu bar popover surface (`.full`, `.mount`, or `.widgets`).
    var popoverMode: PopoverMode = .full
    /// Jumps the widget carousel to an auto-opened widget without reopening.
    let widgetFocus = WidgetFocusState()
    /// Edge-trigger state for the central widget auto-open watcher.
    var previousActiveWidgetIDs: Set<String> = []
    var wasAutoOpenedPopover = false
    /// Global hotkeys registered from `model.shortcuts`.
    var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    var masterHotKeyHandler: EventHandlerRef?
    var shortcutsObserved = false
    /// On-demand Settings window; nil until opened and freed when closed.
    var settingsWindow: SettingsWindowController?
    /// On-demand borderless setup wizard; nil until presented and freed on close.
    var setupWindow: SetupWindowController?
    /// On-demand borderless release-notes window; nil until shown and freed on close.
    var whatsNewWindow: WhatsNewWindowController?

    // Status-item loading animation. Frames are prebuilt SF Symbols and swapped
    // on one timer, so the menu bar keeps its native click and highlight.
    var animationTimer: Timer?
    var currentFrames: [NSImage] = []
    var animationFrameIndex = 0
    var animationKey: String?
    var frameCache: [String: [NSImage]] = [:]
    /// Purple DND crescent overlaid on the battery glyph's top-right corner.
    var dndMoonView: PassthroughImageView?
    /// Transient sound-profile notification shown in the menu bar on change.
    var lastObservedRingerMode: RingerMode?
    var lastObservedDndOn: Bool?
    var activeSoundNotice: MenuBarIconStyle.SoundNotice?
    var soundNoticeWork: DispatchWorkItem?


    /// App menu giving ⌘, its standard job: jump straight to Settings.
    var mirrorAfterAdb = false {
        didSet { syncMirrorLaunchState() }
    }
    var mirrorPendingTarget: String?
    var mirrorPendingPocketed = false
    var mirrorAdbObservationArmed = false
    var mirrorPocketAlwaysObserved = false

}
