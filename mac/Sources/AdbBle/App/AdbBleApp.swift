import AppKit
import Carbon.HIToolbox
import CoreServices
import SwiftUI

private let masterHotKeySignature: OSType = 0x4144_424D // "ADBM"

/// Stable Carbon hotkey ID per configurable action.
private func hotKeyNumber(for action: ShortcutAction) -> UInt32 {
    switch action {
    case .menuBarPane: return 1
    case .notifications: return 2
    case .mount: return 3
    case .mirror: return 4
    case .stream: return 5
    case .clipboard: return 6
    }
}

/// Hosts the menu bar SwiftUI view at full expanded height, pinned to the top
/// of a flipped clipping view. The popover window's height reveals only the
/// visible slice while the SwiftUI layout stays stable.
private final class PopoverHostContainer: NSViewController {
    private let hosting: NSHostingController<MenuBarView>
    private let edgeHosting: PassThroughHostingView<DeviceShadeEdgeOverlay>
    private let clipView = PopoverClipView(frame: NSRect(x: 0, y: 0, width: 360, height: 600))
    private var contentHeight: CGFloat = 0

    init(hosting: NSHostingController<MenuBarView>, shadeState: ShadeAnimationState) {
        self.hosting = hosting
        self.edgeHosting = PassThroughHostingView(rootView: DeviceShadeEdgeOverlay(state: shadeState))
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = clipView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = true
        hosting.view.autoresizingMask = []
        clipView.wantsLayer = true
        clipView.layer?.masksToBounds = true
        clipView.clipsToBounds = true
        clipView.addSubview(hosting.view)

        edgeHosting.translatesAutoresizingMaskIntoConstraints = false
        clipView.addSubview(edgeHosting)
        NSLayoutConstraint.activate([
            edgeHosting.leadingAnchor.constraint(
                equalTo: clipView.leadingAnchor,
                constant: -ShadeEdgeMetrics.horizontalBleed
            ),
            edgeHosting.trailingAnchor.constraint(
                equalTo: clipView.trailingAnchor,
                constant: ShadeEdgeMetrics.horizontalBleed
            ),
            edgeHosting.bottomAnchor.constraint(equalTo: clipView.bottomAnchor),
            edgeHosting.heightAnchor.constraint(equalToConstant: ShadeEdgeMetrics.overlayHeight),
        ])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        layoutHostingView()
    }

    func setContentHeight(_ height: CGFloat) {
        guard height > 0, abs(height - contentHeight) > 0.5 else { return }
        contentHeight = height
        layoutHostingView()
    }

    /// Keep the clipping root view exactly on the popover's visual height for
    /// this frame; AppKit can otherwise update the window frame before the
    /// controller view, leaving the bottom edge/content briefly exposed.
    func syncClipSize(_ size: NSSize) {
        guard size.height > 0 else { return }
        if abs(view.frame.width - size.width) > 0.5 || abs(view.frame.height - size.height) > 0.5 {
            view.frame = NSRect(origin: view.frame.origin, size: size)
        }
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
    }

    private func layoutHostingView() {
        let width = clipView.bounds.width > 0 ? clipView.bounds.width : 360
        let fitting = hosting.preferredContentSize.height > 0
            ? hosting.preferredContentSize.height
            : hosting.view.fittingSize.height
        let height = contentHeight > 0 ? contentHeight : max(fitting, clipView.bounds.height)
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        guard hosting.view.frame != frame else { return }
        hosting.view.frame = frame
    }
}

private final class PopoverClipView: NSView {
    override var isFlipped: Bool { true }
}

private final class PassThroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private static var instance: AppDelegate?

    /// macOS 27.3+ Live Activities owner; nil below 27.3 (custom pills only).
    private var liveActivities: AnyObject?

    private var statusItem: NSStatusItem?
    /// Transparent file-drop surface over the menu bar icon (ADR-008).
    private var statusDropView: StatusDropView?
    private var popover: NSPopover?
    /// Experimental Dots-style borderless floating panel replacing `NSPopover`.
    private var menuBarPanel: MenuBarPanelController?
    /// Centers the battery glyph + collapse chevron with an active pill highlight while open.
    private var isStatusTitleHiddenForFlight = false
    /// Translucent rounded capsule drawn behind the menu bar button while open.
    private var statusActivePillView: NSView?
    private var noticeToast: DetachedNoticeToastController?
    private var deviceSwitcherPopover: NSPopover?
    private let model = AppModel()
    private var lastCloseTime: Date = .distantPast
    /// Mirror state, built on first use so a launch without ADB does no scrcpy
    /// lookup at all.
    private lazy var mirrorSession = MirrorSession(
        adb: model.adb,
        serial: { [weak model] in
            guard let model, model.isAdbConnected else { return nil }
            return model.endpoint?.address
        },
        lowPower: { [weak model] in
            model?.isMirrorLowPower ?? false
        },
        screenOff: { [weak model] in
            model?.isMirrorScreenOffEnabled ?? true
        },
        micForwarding: { [weak model] in
            model?.isMirrorMicForwardingEnabled ?? false
        },
        closeAppOnExit: { [weak model] in
            model?.isMirrorCloseAppOnExitEnabled ?? true
        },
        screenshotDirectory: { [weak model] in
            model?.mirrorScreenshotDirectory ?? MirrorSession.macScreenshotDirectory()
        },
        screenshotReveal: { [weak model] in
            model?.isMirrorScreenshotRevealEnabled ?? false
        },
        isLocked: { [weak model] in
            model?.isPhoneLocked ?? false
        },
        phoneClipboard: { [weak model] text in
            model?.applyMirrorPhoneClipboard(text)
        }
    )

    /// Floating Liquid Glass call pill, allocated only while a call is active.
    private var callPill: CallPillPanelController?
    /// Floating share transfer pill, allocated only while a transfer is visible.
    private var transferPill: TransferPillPanelController?
    /// Finder custom icons for APKs (the Quick Look thumbnail only fills a
    /// corner of the document card).
    private let apkIcons = ApkIconWatcher()
    /// Floating scrcpy mirror window, allocated on the first mirror open.
    private var mirrorPanel: MirrorPanelController?
    /// Spotlight-style clipboard history panel (⌃⌘V), allocated on first use.
    private var spotlightClipboard: SpotlightClipboardController?
    /// Tracks whether the open menu bar popover is showing only the mount card.
    private var isMountOnlyPopover = false
    /// Global hotkeys registered from `model.shortcuts`.
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var masterHotKeyHandler: EventHandlerRef?
    private var shortcutsObserved = false
    /// On-demand Settings window; nil until opened and freed when closed.
    private var settingsWindow: SettingsWindowController?
    /// On-demand borderless setup wizard; nil until presented and freed on close.
    private var setupWindow: SetupWindowController?

    // Status-item loading animation. Frames are prebuilt SF Symbols and swapped
    // on one timer, so the menu bar keeps its native click and highlight.
    private var animationTimer: Timer?
    private var currentFrames: [NSImage] = []
    private var animationFrameIndex = 0
    private var animationKey: String?
    private var frameCache: [String: [NSImage]] = [:]
    /// Purple DND crescent overlaid on the battery glyph's top-right corner.
    private var dndMoonView: PassthroughImageView?
    /// Transient sound-profile notification shown in the menu bar on change.
    private var lastObservedRingerMode: RingerMode?
    private var lastObservedDndOn: Bool?
    private var activeSoundNotice: MenuBarIconStyle.SoundNotice?
    private var soundNoticeWork: DispatchWorkItem?

    static func main() {
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot"), idx + 1 < CommandLine.arguments.count {
            let outPath = CommandLine.arguments[idx + 1]
            let basicPath = outPath.replacingOccurrences(of: ".png", with: "_basic.png")
            takeSnapshot(to: basicPath, hasAdb: false)
            takeSnapshot(to: outPath, hasAdb: true)
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-devices"), idx + 1 < CommandLine.arguments.count {
            let switcherPath = CommandLine.arguments[idx + 1]
            let gattPath = switcherPath.replacingOccurrences(of: ".png", with: "_gatt.png")
            takeDeviceSwitcherSnapshot(to: switcherPath, gatt: false)
            takeDeviceSwitcherSnapshot(to: gattPath, gatt: true)
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-pill"), idx + 1 < CommandLine.arguments.count {
            takeCallPillSnapshot(to: CommandLine.arguments[idx + 1])
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-transfer"), idx + 1 < CommandLine.arguments.count {
            takeTransferPillSnapshot(to: CommandLine.arguments[idx + 1])
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-clip"), idx + 1 < CommandLine.arguments.count {
            takeClipSnapshot(to: CommandLine.arguments[idx + 1])
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-spotlight"), idx + 1 < CommandLine.arguments.count {
            takeSpotlightSnapshot(to: CommandLine.arguments[idx + 1])
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-settings"), idx + 1 < CommandLine.arguments.count {
            let basePath = CommandLine.arguments[idx + 1]
            for pane in SettingsPane.allCases {
                let panePath = basePath.replacingOccurrences(of: ".png", with: "_\(pane.rawValue).png")
                takeSettingsSnapshot(to: panePath, pane: pane)
            }
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-setup"), idx + 1 < CommandLine.arguments.count {
            takeSetupSnapshots(to: CommandLine.arguments[idx + 1])
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-live-activity"), idx + 1 < CommandLine.arguments.count {
            #if !NO_LIVE_ACTIVITIES
            if #available(macOS 27.3, *) {
                takeLiveActivitySnapshot(to: CommandLine.arguments[idx + 1])
            }
            #endif
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        AppDelegate.instance = delegate
        app.delegate = delegate
        app.run()
    }

    private static func takeSnapshot(to path: String, hasAdb: Bool = false) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let model = AppModel(
            startsControlServer: false,
            adbEndpointCacheURL: FileManager.default.temporaryDirectory.appendingPathComponent("adb-endpoint-snapshot.json")
        )
        model.configureMockState(name: "SJ's OnePlus 8T", ip: "192.168.1.80", hasAdb: hasAdb)
        let view = MenuBarView(model: model)
            .preferredColorScheme(.dark)
            .frame(width: 340)
            .padding(10)
            .background(Color(nsColor: NSColor(calibratedRed: 0.14, green: 0.14, blue: 0.15, alpha: 1.0)))
        let hostingView = NSHostingView(rootView: view)
        hostingView.appearance = NSAppearance(named: .darkAqua)
        let targetSize = NSSize(width: 360, height: 460)
        hostingView.frame = NSRect(origin: .zero, size: targetSize)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: targetSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedRed: 0.14, green: 0.14, blue: 0.15, alpha: 1.0)
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)

        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        capture(window, fallback: hostingView, to: path)
    }

    /// Renders the paired-phone switcher list (right-click popover) and the
    /// GATT popover with the Switch list expanded, using realistic fixtures.
    private static func takeDeviceSwitcherSnapshot(to path: String, gatt: Bool) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let model = AppModel(
            startsControlServer: false,
            adbEndpointCacheURL: FileManager.default.temporaryDirectory.appendingPathComponent("adb-endpoint-snapshot.json")
        )
        model.configureMockState(name: "SJ's OnePlus 8T", ip: "192.168.1.80", hasAdb: true)
        model.seedMockPairedDevices()

        let content = Group {
            if gatt {
                GattInfoPopover(model: model, startsWithSwitcher: true)
            } else {
                DeviceSwitcherView(model: model) { _ in }
                    .padding(12)
            }
        }
        .preferredColorScheme(.dark)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            LinearGradient(
                colors: [
                    Color(nsColor: NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.14, alpha: 1)),
                    Color(nsColor: NSColor(calibratedRed: 0.18, green: 0.15, blue: 0.13, alpha: 1))
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )

        let size = gatt ? NSSize(width: 318, height: 520) : NSSize(width: 318, height: 262)
        renderSnapshot(content, size: size, delay: 0.8, to: path)
    }

    /// Renders the Device tab with a seeded clipboard feed for design review.
    private static func takeClipSnapshot(to path: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let model = AppModel(
            startsControlServer: false,
            adbEndpointCacheURL: FileManager.default.temporaryDirectory.appendingPathComponent("adb-endpoint-snapshot.json")
        )
        model.configureMockState(name: "SJ's OnePlus 8T", ip: "192.168.1.80", hasAdb: true)
        model.seedMockClipboardFeed()
        let view = MenuBarView(model: model)
            .preferredColorScheme(.dark)
        let hostingView = NSHostingView(rootView: view)
        hostingView.appearance = NSAppearance(named: .darkAqua)
        let targetSize = NSSize(width: 360, height: 620)
        hostingView.frame = NSRect(origin: .zero, size: targetSize)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: targetSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedRed: 0.14, green: 0.14, blue: 0.15, alpha: 1.0)
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)

        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        capture(window, fallback: hostingView, to: path)
    }

    /// Renders the Spotlight-style clipboard panel with a seeded feed for design review.
    private static func takeSpotlightSnapshot(to path: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let model = AppModel(
            startsControlServer: false,
            adbEndpointCacheURL: FileManager.default.temporaryDirectory.appendingPathComponent("adb-endpoint-snapshot.json")
        )
        model.configureMockState(name: "SJ's OnePlus 8T", ip: "192.168.1.80", hasAdb: true)
        let env = ProcessInfo.processInfo.environment
        if env["ADDBLE_SPOT_EMPTY"] != "1" {
            model.seedMockClipboardFeed()
        }
        let state = SpotlightClipboardState()
        state.isPresented = true
        if env["ADDBLE_SPOT_SELECTED"] == "1" {
            state.isKeyboardSelected = true
            state.selectedIndex = 1
        }
        if let query = env["ADDBLE_SPOT_QUERY"] {
            state.query = query
        }
        let size = NSSize(width: SpotlightClipLayout.canvasWidth, height: 760)
        let view = SpotlightClipboardView(
            model: model,
            state: state,
            onCopy: { _, _ in },
            onPreferredHeightChange: { _ in }
        )
        .frame(width: size.width, height: size.height, alignment: .top)
        renderSpotlightSnapshot(view, size: size, to: path)
    }

    /// Renders one Settings pane over a dark backdrop for layout review.
    /// Uses a throwaway defaults suite so expanded states can be rendered
    /// without touching the user's real settings.
    private static func takeSettingsSnapshot(to path: String, pane: SettingsPane) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let suiteName = "AdbBleSettingsSnapshot"
        guard let defaults = UserDefaults(suiteName: suiteName) else { return }
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(true, forKey: AppModel.Keys.macShareEnabled)
        defaults.set(true, forKey: AppModel.Keys.quietHoursEnabled)
        defaults.set(true, forKey: AppModel.Keys.mirrorScreenshotReveal)
        defaults.set(AppModel.MirrorScreenshotFolder.custom.rawValue, forKey: AppModel.Keys.mirrorScreenshotFolder)
        defaults.set(NSHomeDirectory() + "/Desktop", forKey: AppModel.Keys.mirrorScreenshotCustomPath)
        let model = AppModel(
            defaults: defaults,
            startsControlServer: false,
            adbEndpointCacheURL: FileManager.default.temporaryDirectory.appendingPathComponent("adb-endpoint-snapshot.json")
        )
        model.configureMockState(name: "SJ's OnePlus 8T", ip: "192.168.1.80", hasAdb: true)
        model.setup.seedSnapshotDevices([
            SetupDeviceRecord(
                identity: "KB2001",
                serial: "192.168.1.80:42539",
                name: "KB2001",
                model: "OnePlus 8T",
                pairedAt: Date().addingTimeInterval(-10800)
            )
        ])
        let size = NSSize(width: 820, height: 920)
        let view = SettingsWindowView(model: model, initialPane: pane)
            .frame(width: size.width, height: size.height)
            .background(
                LinearGradient(
                    colors: [
                        Color(nsColor: NSColor(calibratedRed: 0.13, green: 0.14, blue: 0.17, alpha: 1)),
                        Color(nsColor: NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.10, alpha: 1))
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        renderSnapshot(view, size: size, delay: 0.7, to: path)
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// Renders the panel over a white backdrop so the behind-window glass
    /// composites like the reference Spotlight clipboard screenshot.
    private static func renderSpotlightSnapshot<V: View>(_ view: V, size: NSSize, to path: String) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let frame = NSRect(
            x: (screen.frame.midX - size.width / 2).rounded(),
            y: (screen.frame.midY - size.height / 2).rounded(),
            width: size.width,
            height: size.height
        )
        let backdrop = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        backdrop.backgroundColor = .white
        backdrop.isOpaque = true
        backdrop.ignoresMouseEvents = true
        backdrop.level = .floating
        backdrop.orderFront(nil)

        let hostingView = NSHostingView(rootView: view)
        hostingView.appearance = NSAppearance(named: .darkAqua)
        hostingView.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        window.isMovable = false
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)

        RunLoop.current.run(until: Date().addingTimeInterval(0.9))
        let cgRect = CGRect(
            x: frame.minX,
            y: screen.frame.height - frame.maxY,
            width: frame.width,
            height: frame.height
        )
        if let cgImage = CGWindowListCreateImage(
            cgRect,
            .optionOnScreenOnly,
            kCGNullWindowID,
            [.boundsIgnoreFraming, .bestResolution]
        ) {
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
        }
        window.orderOut(nil)
        backdrop.orderOut(nil)
    }

    /// Renders both call pill states over a wallpaper for design review.
    private static func takeCallPillSnapshot(to path: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        let view = CallPillShowcase(
            ringing: PhoneCallState(
                state: "ringing",
                name: "Aarav Mehta",
                number: "+91 98765 43210",
                contactHash: "preview",
                notifKey: nil
            ),
            active: PhoneCallState(
                state: "active",
                name: "Aarav Mehta",
                number: "+91 98765 43210",
                contactHash: "preview",
                notifKey: nil
            )
        )
        renderSnapshot(view, size: NSSize(width: 520, height: 300), delay: 0.9, to: path)
    }

    private static func takeTransferPillSnapshot(to path: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        renderSnapshot(TransferPillShowcase(), size: NSSize(width: 520, height: 740), delay: 1.0, to: path)
    }

    /// Renders the macOS 27.3 Live Activity cards over the wallpaper for design review.
    #if !NO_LIVE_ACTIVITIES
    @available(macOS 27.3, *)
    private static func takeLiveActivitySnapshot(to path: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        renderSnapshot(LiveActivityShowcase(), size: NSSize(width: 760, height: 1010), delay: 1.0, to: path)
    }
    #endif

    /// Renders every setup wizard step over a colorful backdrop for design review.
    private static func takeSetupSnapshots(to path: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let model = AppModel(
            startsControlServer: false,
            adbEndpointCacheURL: FileManager.default.temporaryDirectory.appendingPathComponent("adb-endpoint-snapshot.json")
        )
        model.configureMockState(name: "KB2001", ip: "192.168.1.80", hasAdb: true)
        let setup = model.setup
        setup.isPresented = true
        setup.apkPath = FileManager.default.currentDirectoryPath + "/build/android/adb-ble.apk"
        let record = SetupDeviceRecord(
            identity: "KB2001",
            serial: "192.168.1.80:42539",
            name: "KB2001",
            model: "OnePlus 8T",
            pairedAt: Date()
        )
        let device = AdbDevice(
            serial: "192.168.1.80:42539",
            model: "KB2001",
            state: "device",
            hardwareId: "KB2001"
        )
        let pad: CGFloat = 30

        func render(_ name: String, dark: Bool = true) {
            let view = SetupWizardView(model: model)
                .shadow(color: .black.opacity(0.35), radius: 20, y: 10)
                .padding(pad)
                .background {
                    ZStack {
                        LinearGradient(
                            colors: [
                                Color(nsColor: NSColor(calibratedRed: 0.16, green: 0.27, blue: 0.40, alpha: 1)),
                                Color(nsColor: NSColor(calibratedRed: 0.34, green: 0.20, blue: 0.40, alpha: 1)),
                                Color(nsColor: NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.16, alpha: 1))
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        Circle()
                            .fill(Color.cyan.opacity(0.35))
                            .frame(width: 260, height: 260)
                            .blur(radius: 60)
                            .offset(x: 150, y: -180)
                        Circle()
                            .fill(Color.orange.opacity(0.30))
                            .frame(width: 220, height: 220)
                            .blur(radius: 60)
                            .offset(x: -150, y: 170)
                    }
                    .clipped()
                }
                .fixedSize(horizontal: true, vertical: true)
                .environment(\.colorScheme, dark ? .dark : .light)
            let out = path.replacingOccurrences(of: ".png", with: "_\(name).png")
            renderSetupSnapshot(view, dark: dark, to: out)
        }

        // Welcome: first launch, no phones yet.
        setup.step = .welcome
        render("welcome")
        render("welcome_light", dark: false)

        // Connect: phone attached over ADB, already registered.
        setup.step = .connect
        setup.intent = .addPhone
        setup.devices = [device]
        render("connect")

        // Install: release APK ready, app already on the phone.
        setup.seedSnapshotDevices([record])
        setup.step = .install
        setup.isInstalled = true
        setup.hasShizukuManagerInstalled = true
        setup.signerMatches = true
        setup.signerDigest = String(repeating: "ab", count: 32)
        render("install")

        // Options: phone settings checklist.
        setup.step = .preferences
        setup.pairResult = .success("Linked to this Mac")
        render("preferences")

        // Done: linked and ready.
        setup.step = .done
        setup.lastSetup = record
        render("done")
    }

    /// Snapshot window for the setup wizard over a light or dark appearance.
    private static func renderSetupSnapshot<V: View>(_ view: V, dark: Bool, to path: String) {
        let hostingView = NSHostingView(rootView: view)
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        hostingView.appearance = appearance
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        let size = NSSize(
            width: max(SetupWizardLayout.width, fitting.width),
            height: max(SetupWizardLayout.minHeight, fitting.height)
        )
        hostingView.frame = NSRect(origin: .zero, size: size)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        window.backgroundColor = .black
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)

        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        capture(window, fallback: hostingView, to: path)
    }

    /// Borderless dark snapshot window shared by the design-review renders.
    private static func renderSnapshot<V: View>(_ view: V, size: NSSize, delay: TimeInterval, to path: String) {
        let hostingView = NSHostingView(rootView: view)
        hostingView.appearance = NSAppearance(named: .darkAqua)
        hostingView.frame = NSRect(origin: .zero, size: size)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)

        RunLoop.current.run(until: Date().addingTimeInterval(delay))
        capture(window, fallback: hostingView, to: path)
    }

    private static func capture(_ window: NSWindow, fallback: NSView, to path: String) {
        if let windowNumber = CGWindowID(exactly: window.windowNumber),
           let cgImage = CGWindowListCreateImage(.null, .optionIncludingWindow, windowNumber, [.boundsIgnoreFraming, .bestResolution]) {
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
                window.orderOut(nil)
                return
            }
        }

        guard let bitmap = fallback.bitmapImageRepForCachingDisplay(in: fallback.bounds) else {
            window.orderOut(nil)
            return
        }
        fallback.cacheDisplay(in: fallback.bounds, to: bitmap)
        if let png = bitmap.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        window.orderOut(nil)
    }

    /// App menu giving ⌘, its standard job: jump straight to Settings.
    static func makeMainMenu() -> NSMenu {
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "AdbBle"
        let appMenu = NSMenu(title: appName)
        appMenu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettingsTab), keyEquivalent: ","))
        appMenu.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        let appMenuItem = NSMenuItem()
        appMenuItem.submenu = appMenu
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        let editMenuItem = NSMenuItem()
        editMenuItem.submenu = editMenu
        let mainMenu = NSMenu()
        mainMenu.addItem(appMenuItem)
        mainMenu.addItem(editMenuItem)
        return mainMenu
    }

    @objc private func openSettingsTab() {
        showSettingsWindow()
    }

    /// Opens the on-demand Settings window. The window and its SwiftUI tree
    /// are built only on first open; closing it frees them (`settingsWindow`
    /// returns to nil and the app goes back to menu-bar-only).
    private func showSettingsWindow() {
        if isMenuBarPanelShown {
            closePopover()
        }
        spotlightClipboard?.hide()
        let controller = settingsWindow ?? SettingsWindowController(model: model) { [weak self] closed in
            self?.settingsWindowDidClose(closed)
        }
        settingsWindow = controller
        controller.show()
    }

    private func settingsWindowDidClose(_ controller: SettingsWindowController) {
        // Ignore a stale close callback: Settings may have been reopened first.
        guard settingsWindow === controller, !controller.isVisible else { return }
        settingsWindow = nil
        if mirrorPanel?.keepsRegularActivation != true {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    /// Opens the borderless floating setup wizard. The window and its SwiftUI
    /// tree are built only when setup is presented (first launch with no phone,
    /// or a Settings action) and freed when it closes.
    private func showSetupWindow() {
        if isMenuBarPanelShown {
            closePopover()
        }
        spotlightClipboard?.hide()
        let controller = setupWindow ?? SetupWindowController(model: model) { [weak self] closed in
            self?.setupWindowDidClose(closed)
        }
        setupWindow = controller
        controller.show()
    }

    private func hideSetupWindow() {
        setupWindow?.hide()
    }

    private func setupWindowDidClose(_ controller: SetupWindowController) {
        // Ignore a stale close callback: setup may have been reopened first.
        guard setupWindow === controller, !controller.isVisible else { return }
        setupWindow = nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = Self.makeMainMenu()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            let drop = StatusDropView(frame: button.bounds)
            drop.autoresizingMask = [.width, .height]
            drop.onOpen = { [weak self] in self?.togglePopover(nil) }
            drop.onSecondaryClick = { [weak self] in self?.showDeviceSwitcher() }
            drop.onFiles = { [weak self] urls in
                guard let self else { return }
                self.model.shareToPhone(urls)
            }
            drop.onDragEnter = { [weak self] urls in
                self?.showDropHint(urls)
            }
            drop.onDragExit = { [weak self] in
                self?.endDropHint()
            }
            button.addSubview(drop)
            statusDropView = drop
        }
        self.statusItem = item

        // CLI `adbble mirror` and the dock tile open/close the window; the window lives here.
        model.onOpenSettings = { [weak self] in
            self?.showSettingsWindow()
        }
        model.setup.onPresent = { [weak self] in
            self?.showSetupWindow()
        }
        model.setup.onDismiss = { [weak self] in
            self?.hideSetupWindow()
        }
        model.mirrorWindowRequest = { [weak self] request in
            guard let self else { return }
            if request.open {
                self.showMirrorWindow(targetPackage: request.targetPackage)
            } else {
                self.mirrorPanel?.hide()
            }
        }
        IconCache.shared.onAppIconStored = { [weak model] pkg in
            guard let model, model.isSpotlightAppsEnabled,
                  let installed = model.phoneInstalledApps.first(where: { $0.pkg == pkg })
            else { return }
            SpotlightAppIndexer.shared.updateIcon(for: installed, deviceName: model.deviceName ?? "Android")
        }
        model.onMirrorDisplayPower = { [weak self] on, delay in
            self?.mirrorSession.setDisplayPower(on: on, after: delay)
        }
        // Mac copies while mirror-live route native (ADR-0014).
        model.onMirrorMacClip = { [weak self] text in
            self?.mirrorSession.sendMacClipboard(text)
        }

        observeMenuIcon()
        observeActiveCall()
        observeTransfer()
        observeMirrorState()
        #if !NO_LIVE_ACTIVITIES
        if #available(macOS 27.3, *) {
            let manager = LiveActivityManager(model: model)
            manager.onStateChanged = { [weak self] in
                self?.refreshCallPill()
                self?.refreshTransferPill()
            }
            liveActivities = manager
            manager.start()
        }
        #endif
        #if DEBUG
        // Manual stub trigger (`scripts/simulate-call.sh`, debug builds only):
        // launch with `--simulate-call ringing|active` to drive the real call UI.
        if let idx = CommandLine.arguments.firstIndex(of: "--simulate-call"),
           idx + 1 < CommandLine.arguments.count {
            let state = CommandLine.arguments[idx + 1]
            if state == "ringing" || state == "active" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    self?.model.simulateCall(state: state)
                }
            }
        }
        #endif
        if mirrorSession.hasPendingDeviceRestore {
            if model.isAdbConnected {
                mirrorSession.restorePendingDeviceState()
            } else {
                observeMirrorAdb()
            }
        }
        setupDistributedNotifications()
        registerMasterHotKeys()
        // Register UNUserNotificationCenter delegate and categories on launch so
        // native banner actions work even before any clipboard notification fires.
        _ = MacNotificationHub.shared
        apkIcons.start()
        claimAPKDefaultHandler()
        // First launch with no registered phone opens onboarding in the floating wizard.
        model.setup.startIfNeeded()
        observeMirrorPocketAlways()
        if model.isMirrorPocketAlwaysEnabled {
            DispatchQueue.main.async { [weak self] in
                self?.showMirrorWindow(targetPackage: nil, pocketed: true, idlePocket: true)
            }
        }
    }

    /// Once per install: make AdbBle the default opener for `.apk` files
    /// (double-click installs on the phone) instead of an archive app.
    /// One-time only, so a later user choice in Get Info is respected.
    private func claimAPKDefaultHandler() {
        let key = "didClaimAPKDefaultHandler"
        guard !UserDefaults.standard.bool(forKey: key),
              let bundleID = Bundle.main.bundleIdentifier else { return }
        // Persist only on success, so a failed first-launch claim retries next launch.
        let statuses = ["com.android.package-archive", "public.archive.apk"].map {
            LSSetDefaultRoleHandlerForContentType($0 as CFString, .all, bundleID as CFString)
        }
        if statuses.contains(noErr) { UserDefaults.standard.set(true, forKey: key) }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.ensureControlServer()
    }

    func applicationWillTerminate(_ notification: Notification) {
        unregisterMasterHotKeys()
        // Stop scrcpy first: a mirror process must not outlive the app.
        mirrorPanel?.shutdown()
        // Drop the GATT link so the Android stops believing the Mac is still
        // attached and resumes advertising for the next launch.
        model.ble.disconnectGatt()
    }

    private func setupDistributedNotifications() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(forName: NSNotification.Name("in.sj010.adbble.pull"), object: nil, queue: .main) { [weak self] _ in
            self?.model.pullClipboard()
        }
        center.addObserver(forName: NSNotification.Name("in.sj010.adbble.push"), object: nil, queue: .main) { [weak self] _ in
            self?.model.pushClipboard()
        }
        center.addObserver(forName: NSNotification.Name("in.sj010.adbble.refresh"), object: nil, queue: .main) { [weak self] _ in
            self?.model.refreshClipboard()
        }
        center.addObserver(forName: NSNotification.Name("in.sj010.adbble.mount"), object: nil, queue: .main) { [weak self] _ in
            self?.model.toggleStorageMount()
        }
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        if let pkg = SpotlightAppIndexer.package(from: userActivity) {
            showMirrorWindow(targetPackage: pkg)
            return true
        }
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            // Finder double-click on an .apk: install it on the phone.
            if url.isFileURL {
                if url.pathExtension.lowercased() == "apk" {
                    model.installAPK(url)
                }
                continue
            }
            switch url.host {
            case "pull":
                model.pullClipboard()
            case "push":
                model.pushClipboard()
            case "refresh":
                model.refreshClipboard()
            case "mount":
                model.toggleStorageMount()
            case "share":
                model.ingestShareURL(url)
            case "download-shares":
                model.downloadAllShares()
            case "call":
                // Live Activity card buttons (adbble:// links; see
                // LiveActivityURL for why these are not App Intents).
                if let action = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "action" })?.value {
                    model.respondToCall(action)
                }
            case "transfer":
                if let action = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "action" })?.value {
                    switch action {
                    case "cancel": model.cancelTransfer()
                    case "accept": model.acceptPendingShares()
                    case "reject": model.rejectPendingShares()
                    case "retry": model.retryTransfer()
                    case "install": model.installSharedAPK()
                    case "finder": model.revealTransferInFinder()
                    case "dismiss": model.dismissTransfer()
                    default: break
                    }
                }
            default:
                break
            }
        }
    }

    /// Opens the floating mirror window. ADB is the gate: with no transport
    /// the tap starts `enableAdb()` (fetch + connect in one step) and the
    /// window opens as soon as the transport lands — a dead tap with no
    /// feedback was the bug. The pending open times out after 30s so a
    /// failed connect cannot pop the window up minutes later.
    private var mirrorAfterAdb = false {
        didSet { syncMirrorLaunchState() }
    }
    private var mirrorPendingTarget: String?
    private var mirrorPendingPocketed = false
    private var mirrorAdbObservationArmed = false
    private var mirrorPocketAlwaysObserved = false

    private func showMirrorWindow(
        targetPackage: String? = nil,
        pocketed: Bool = false,
        idlePocket: Bool = false
    ) {
        if let targetPackage, !targetPackage.isEmpty {
            Task { [weak model] in
                _ = await model?.loadMirrorAppIcon(package: targetPackage)
            }
        }
        let wantsPocket = pocketed
        // Always-on pocket mode attaches the pocket wedge on launch without
        // starting ADB or scrcpy; mirror starts only when the user opens it.
        // Explicit CLI `adbble mirror` still opens a live mirror.
        if idlePocket && wantsPocket && targetPackage == nil {
            openMirrorWindow(targetPackage: nil, pocketed: true, idlePocket: true)
            return
        }
        guard model.isAdbConnected else {
            guard !mirrorAfterAdb else { return }
            model.mirrorErrorText = nil
            mirrorPendingTarget = targetPackage
            mirrorPendingPocketed = wantsPocket
            mirrorAfterAdb = true
            model.enableAdb()
            observeMirrorAdb()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(30))
                guard let self, self.mirrorAfterAdb else { return }
                self.mirrorAfterAdb = false
                self.mirrorPendingTarget = nil
                self.mirrorPendingPocketed = false
                if !self.model.isAdbConnected {
                    self.model.mirrorErrorText = "ADB did not connect in 30s"
                }
            }
            return
        }
        openMirrorWindow(targetPackage: targetPackage, pocketed: wantsPocket)
    }

    /// Mirror tile action. With "Always on pocket mode" on, the tile removes
    /// the mirror window while it is shown, and reopens it when it is gone.
    private func handleMirrorAction(targetPackage: String?) {
        if targetPackage == nil, model.isMirrorPocketAlwaysEnabled {
            if mirrorPanel?.isVisible == true || model.isMirrorLive
                || model.isMirrorLaunching || mirrorAfterAdb {
                removePocketMirror()
            } else {
                showMirrorWindow(targetPackage: nil, pocketed: true, idlePocket: true)
            }
            return
        }
        showMirrorWindow(targetPackage: targetPackage)
    }

    private func removePocketMirror() {
        mirrorAfterAdb = false
        mirrorPendingTarget = nil
        mirrorPendingPocketed = false
        mirrorPanel?.hide()
        model.isMirrorPocketed = false
    }

    /// Live follow of "Always on pocket mode": on opens/pockets the mirror,
    /// off restores an existing pocketed panel to normal.
    private func observeMirrorPocketAlways() {
        guard !mirrorPocketAlwaysObserved else { return }
        mirrorPocketAlwaysObserved = true
        withObservationTracking {
            _ = model.isMirrorPocketAlwaysEnabled
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.mirrorPocketAlwaysObserved = false
                if self.model.isMirrorPocketAlwaysEnabled {
                    if self.mirrorPanel?.isVisible == true {
                        self.mirrorPanel?.setPocketed(true)
                    } else {
                        self.showMirrorWindow(targetPackage: nil, pocketed: true, idlePocket: true)
                    }
                } else {
                    self.mirrorPanel?.setPocketed(false)
                }
                self.observeMirrorPocketAlways()
            }
        }
    }

    private func syncMirrorLaunchState() {
        let phase = mirrorSession.phase
        model.setMirrorLive(phase == .live)
        model.isMirrorLaunching = mirrorAfterAdb || phase == .checking || phase == .starting
        switch phase {
        case .failed(let message):
            model.mirrorErrorText = message
        case .needsScrcpy:
            model.mirrorErrorText = "scrcpy is missing — brew install scrcpy"
        case .starting, .live:
            model.mirrorErrorText = nil
        case .checking, .idle:
            break
        }
    }

    private func observeMirrorState() {
        withObservationTracking {
            _ = mirrorSession.phase
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncMirrorLaunchState()
                self.observeMirrorState()
            }
        }
    }

    /// One observation serves both mirror ADB gates: the pending open
    /// (tap with ADB down) and a live run whose transport drops. Re-arms
    /// while either is wanted; `openMirrorWindow` arms the live half.
    private func observeMirrorAdb() {
        guard !mirrorAdbObservationArmed else { return }
        mirrorAdbObservationArmed = true
        withObservationTracking {
            _ = model.isAdbConnected
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.mirrorAdbObservationArmed = false
                if self.model.isAdbConnected {
                    self.mirrorSession.restorePendingDeviceState()
                    if self.mirrorAfterAdb {
                        self.mirrorAfterAdb = false
                        let target = self.mirrorPendingTarget
                        let pocket = self.mirrorPendingPocketed
                        self.mirrorPendingTarget = nil
                        self.mirrorPendingPocketed = false
                        self.openMirrorWindow(targetPackage: target, pocketed: pocket)
                    }
                } else {
                    if self.mirrorSession.isMirroring {
                        self.mirrorSession.handleAdbDisconnect()
                    }
                    if self.mirrorAfterAdb || self.mirrorSession.isMirroring || self.mirrorSession.hasPendingDeviceRestore {
                        self.observeMirrorAdb()
                    }
                }
            }
        }
    }

    private func openMirrorWindow(
        targetPackage: String? = nil,
        pocketed: Bool = false,
        idlePocket: Bool = false
    ) {
        let controller = mirrorPanel ?? MirrorPanelController(session: mirrorSession, model: model)
        controller.onReadyToShow = { [weak self] in
            self?.closePopover()
        }
        mirrorPanel = controller
        if !idlePocket, let targetPackage, !targetPackage.isEmpty {
            model.recordMirrorLaunch(targetPackage)
        }
        controller.show(
            targetPackage: targetPackage,
            pocketOnPresent: pocketed,
            idleOnPresent: idlePocket)
        observeMirrorAdb()
    }

    private func observeMenuIcon() {
        withObservationTracking {
            applyStatusItem()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeMenuIcon()
            }
        }
    }

    /// The call pill follows `activeCall` through ringing → answered → ended.
    private func observeActiveCall() {
        withObservationTracking {
            _ = model.activeCall
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeActiveCall()
                self?.refreshCallPill()
            }
        }
    }

    /// Pills are pre-27.3 fallback UI only; on 27.3+ Live Activities own
    /// call/transfer UI even when the system has them disabled/refused.
    private var pillsEnabled: Bool {
        #if NO_LIVE_ACTIVITIES
        return true
        #else
        if #available(macOS 27.3, *) { return false }
        return true
        #endif
    }

    private func refreshCallPill() {
        guard let call = model.activeCall, call.state != "ended" else {
            dismissCallPill()
            return
        }
        guard pillsEnabled else {
            dismissCallPill()
            return
        }
        // The pill is the only call UI; the popover never opens during a call.
        if isMenuBarPanelShown {
            closePopover()
            return
        }
        let controller = callPill ?? CallPillPanelController(
            anchor: { [weak self] in
                self?.statusItem?.button?.window?.frame
            },
            onSwipe: { [weak self] in
                self?.dismissCallPill()
            }
        )
        callPill = controller
        controller.show(
            call: call,
            onAccept: { [weak self] in self?.model.respondToCall("accept") },
            onDecline: { [weak self] in self?.model.respondToCall("reject") },
            loadAvatar: { [weak self] hash in
                guard let self else { return nil }
                return await self.model.loadCallAvatar(hash: hash)
            }
        )
        // Move any active transfer pill to top-center while the call pill owns the status item.
        refreshTransferPill()
    }

    /// True only when the call pill itself is on screen, so a transfer
    /// pill centers only then (never on 27.3+, where pills are off).
    private var isCallPillVisible: Bool {
        guard pillsEnabled, model.activeCall != nil else { return false }
        return true
    }

    private func dismissCallPill() {
        callPill?.hide { [weak self] in
            self?.callPill = nil
        }
        refreshTransferPill()
    }

    /// The transfer pill follows `model.transfer` through progress → result.
    private func observeTransfer() {
        withObservationTracking {
            _ = model.transfer
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeTransfer()
                self?.refreshTransferPill()
            }
        }
    }

    private func refreshTransferPill() {
        guard let transfer = model.transfer else {
            // A drag hovering the icon owns the capsule until it drops or leaves.
            if transferPill?.isShowingDropHint != true {
                dismissTransferPill()
            }
            return
        }
        // The drop landed: the "Release to send" hint has done its job. Clear
        // it here, before the hand-over below, or the capsule stays on the
        // hint forever when the Live Activity takes the transfer instead of
        // the pill (the pill's show() is the only other place that clears it).
        if transferPill?.isShowingDropHint == true {
            transferPill?.endDropHint()
        }
        // 27.3+: Live Activities own transfer UI unconditionally (no pill
        // fallback when disabled/refused). Pre-27.3: pill below.
        guard pillsEnabled else {
            dismissTransferPill()
            return
        }
        transferPillPanel().show(
            transfer: transfer,
            centered: isCallPillVisible,
            onCancel: { [weak self] in
                Task { @MainActor in self?.model.cancelTransfer() }
            },
            onAccept: { [weak self] in
                Task { @MainActor in self?.model.acceptPendingShares() }
            },
            onReject: { [weak self] in
                Task { @MainActor in self?.model.rejectPendingShares() }
            },
            onRetry: { [weak self] in
                Task { @MainActor in self?.model.retryTransfer() }
            },
            onShowInFinder: { [weak self] in
                Task { @MainActor in self?.model.revealTransferInFinder() }
            },
            onInstall: { [weak self] in
                Task { @MainActor in self?.model.installSharedAPK() }
            },
            onDismiss: { [weak self] in
                Task { @MainActor in self?.model.dismissTransfer() }
            }
        )
    }

    private func dismissTransferPill() {
        transferPill?.hide { [weak self] in
            self?.transferPill = nil
        }
    }

    private func transferPillPanel() -> TransferPillPanelController {
        if let transferPill { return transferPill }
        let controller = TransferPillPanelController(
            anchor: { [weak self] in
                self?.statusItem?.button?.window?.frame
            }
        )
        transferPill = controller
        return controller
    }

    /// A Finder drag is over the status item: preview the share so the drop has
    /// a visible destination. Letting go turns this capsule into the transfer.
    private func showDropHint(_ urls: [URL]) {
        guard pillsEnabled else { return }
        // Busy: no hint pill (the drop would be ignored), but re-show the
        // active transfer so the drop visibly lands somewhere.
        guard model.transfer?.isActive != true else { refreshTransferPill(); return }
        let name = urls.count == 1
            ? (urls.first?.lastPathComponent ?? "Share")
            : "\(urls.count) items"
        transferPillPanel().showDropHint(
            TransferDropHint(
                name: name,
                isFolder: AppModel.isFolderSend(urls),
                itemCount: urls.count
            ),
            centered: model.activeCall != nil,
            tint: model.phoneTheme?.adaptivePrimary(for: .dark) ?? .accentColor
        )
    }

    private func endDropHint() {
        guard transferPill?.isShowingDropHint == true else { return }
        transferPill?.endDropHint()
        refreshTransferPill()
    }

    /// Menu bar treatment:
    /// - transient sound-profile notification when ringer/DND changes
    /// - charging / on battery: battery glyph + percentage (plus `· unread` with bell.badge when unread BLE notifications > 0);
    ///   with phone DND on, a purple moon overlaps the glyph's top-right corner
    /// - Basic BLE without battery telemetry + unread BLE notifications: bell.badge + unread count
    /// - no telemetry yet: the connection glyph only
    private func applyStatusItem() {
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
            updateDndMoonOverlay(on: button, show: false)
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
        if showActivePill {
            // Keep natural variableLength so AppKit doesn't add extra status-item
            // padding that shoves neighboring icons left.
            statusItem?.length = NSStatusItem.variableLength
            button.image = Self.activePillImage(base: image)
            button.imagePosition = .imageOnly
            button.attributedTitle = NSAttributedString()
        } else {
            statusItem?.length = NSStatusItem.variableLength
            updateStatusActivePill(on: button, show: false)
            button.imagePosition = .imageLeading

            if let title = style.title {
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                    .baselineOffset: 0.5,
                ]
                if let tint = style.tintColor {
                    attrs[.foregroundColor] = tint
                }
                // Breathing room around the DND moon overlay on its right side.
                let paddedTitle = style.showsDndMoon ? "\u{00A0}\u{00A0}" + title : title
                button.attributedTitle = NSAttributedString(string: paddedTitle, attributes: attrs)
            } else {
                button.attributedTitle = NSAttributedString()
            }
        }

        // Deferred one turn so the status item has laid out the new
        // image/title before the moon and active pill are anchored to its rect.
        let showsDndMoon = style.showsDndMoon
        DispatchQueue.main.async { [weak self, weak button] in
            if let button {
                self?.updateStatusActivePill(on: button, show: showActivePill)
            }
            self?.updateDndMoonOverlay(on: button, show: showsDndMoon)
        }
    }

    /// Renders the battery glyph and a subtle upward chevron side-by-side,
    /// vertically centered, for the open menu bar pill state.
    private static func activePillImage(base: NSImage?) -> NSImage? {
        let chevronCfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor.labelColor.withAlphaComponent(0.78)]))
        guard let chevron = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Close")?
            .withSymbolConfiguration(chevronCfg) else {
            return base
        }
        guard let base else { return chevron }

        let gap: CGFloat = 5
        let baseSize = base.size
        let chevSize = chevron.size
        let totalSize = NSSize(
            width: ceil(baseSize.width + gap + chevSize.width),
            height: ceil(max(baseSize.height, chevSize.height))
        )
        let composed = NSImage(size: totalSize, flipped: false) { _ in
            let baseY = (totalSize.height - baseSize.height) / 2
            let chevY = (totalSize.height - chevSize.height) / 2
            let baseRect = NSRect(x: 0, y: baseY, width: baseSize.width, height: baseSize.height)
            if base.isTemplate {
                let tinted = base.copy() as? NSImage ?? base
                tinted.isTemplate = false
                NSColor.labelColor.setFill()
                if let ctx = NSGraphicsContext.current?.cgContext,
                   let cg = tinted.cgImage(forProposedRect: nil, context: NSGraphicsContext.current, hints: nil) {
                    ctx.saveGState()
                    ctx.clip(to: baseRect, mask: cg)
                    ctx.fill(baseRect)
                    ctx.restoreGState()
                } else {
                    base.draw(in: baseRect)
                }
            } else {
                base.draw(in: baseRect)
            }
            chevron.draw(in: NSRect(x: baseSize.width + gap, y: chevY, width: chevSize.width, height: chevSize.height))
            return true
        }
        composed.isTemplate = false
        return composed
    }

    /// Keeps a subtle translucent rounded capsule behind the status item while
    /// the panel is open, matching macOS Control Center / active menu bar pills.
    private func updateStatusActivePill(on button: NSStatusBarButton, show: Bool) {
        guard show else {
            statusActivePillView?.removeFromSuperview()
            statusActivePillView = nil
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
    }

    private func updateSoundProfileNotice() {
        guard model.isGattConnected else {
            soundNoticeWork?.cancel()
            soundNoticeWork = nil
            activeSoundNotice = nil
            lastObservedRingerMode = nil
            lastObservedDndOn = nil
            return
        }

        let dnd = model.isPhoneDndOn
        let ringer = model.ringerMode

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

    private func showSoundNotice(_ notice: MenuBarIconStyle.SoundNotice) {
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

    /// Purple crescent overlapping the battery glyph's top-right corner
    /// while phone DND is on. An overlay subview, so the glyph keeps its
    /// template tint and the moon stays purple on top of it.
    private func updateDndMoonOverlay(on button: NSStatusBarButton?, show: Bool) {
        guard let button else { return }
        guard show else {
            dndMoonView?.removeFromSuperview()
            dndMoonView = nil
            return
        }
        let moon = Self.dndMoonImage()
        let view = dndMoonView ?? PassthroughImageView()
        view.image = moon
        view.imageScaling = .scaleNone
        view.toolTip = "Do Not Disturb on phone"
        if view.superview !== button {
            button.addSubview(view)
        }
        dndMoonView = view

        guard let cell = button.cell else { return }
        let rect = cell.imageRect(forBounds: button.bounds)
        let moonSize = moon.size
        // Status buttons are flipped (origin top-left): the glyph's top is
        // rect.minY. Anchor the moon at that corner, lifted above the glyph
        // line and nudged right so it keeps a gap from glyph and digits.
        let y = button.isFlipped
            ? rect.minY - moonSize.height * 0.65
            : rect.maxY - moonSize.height * 0.35
        view.frame = NSRect(
            x: rect.maxX - moonSize.width * 0.05,
            y: y,
            width: moonSize.width,
            height: moonSize.height
        )
    }

    private static func dndMoonImage() -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.systemPurple]))
        let image = NSImage(
            systemSymbolName: "moon.fill",
            accessibilityDescription: "Do Not Disturb on phone"
        )?.withSymbolConfiguration(config) ?? NSImage()
        image.isTemplate = false
        return image
    }

    // MARK: - Status item loading animation

    private func staticImage(for style: MenuBarIconStyle.Style) -> NSImage? {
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

    private func animationFrames(for motion: MenuBarIconStyle.Motion, symbol: String) -> [NSImage] {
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

    private func startSymbolAnimation(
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

    private func stopSymbolAnimation() {
        animationTimer?.invalidate()
        animationTimer = nil
        animationKey = nil
        currentFrames = []
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        toggleMenuBarPane()
    }

    private var isMenuBarPanelShown: Bool {
        menuBarPanel?.isVisible == true || popover?.isShown == true
    }

    private var flightBatteryTint: Color {
        guard let pct = model.batteryPct else { return .secondary }
        if model.isCharging { return .green }
        if pct <= 10 { return .red }
        if pct <= 20 { return .orange }
        return .primary
    }

    private var canFlyBatteryPct: Bool {
        model.isGattConnected && model.batteryPct != nil && activeSoundNotice == nil && !isMountOnlyPopover && !model.isNotificationsPresented
    }

    /// Same as clicking the menu bar icon: show the pane, or close it when open.
    private func toggleMenuBarPane() {
        if isMenuBarPanelShown {
            closePopover()
            return
        }
        if Date().timeIntervalSince(lastCloseTime) < 0.2 {
            return
        }
        // Opens the app and dismisses the floating call pill (showPopover does).
        showPopover()
    }

    private func showPopover(openNotifications: Bool = false, mountOnly: Bool = false) {
        guard let button = statusItem?.button else { return }

        spotlightClipboard?.hide()
        isMountOnlyPopover = mountOnly
        menuBarPanel?.forceCloseImmediate()

        let screen = button.window?.screen
            ?? button.window.flatMap { win in NSScreen.screens.first { $0.frame.intersects(win.frame) } }
            ?? NSScreen.main

        dismissCallPill()
        if openNotifications {
            model.isNotificationsPresented = true
        } else if model.isNotificationsPresented {
            model.clearMenuBarNotifications()
        }
        if !model.isAdbConnected && !model.isAdbAutoConnectBlocked {
            Task { @MainActor [model] in
                _ = await model.syncExternalAdbConnection(startDaemonIfNeeded: false)
            }
        }

        let shadeState = ShadeAnimationState()
        let flightState = MenuBarBatteryFlightState()
        let rootView = MenuBarView(
            model: model,
            screenHeight: screen?.visibleFrame.height,
            shadeState: shadeState,
            batteryFlightState: flightState,
            mountOnly: mountOnly,
            onMirror: { [weak self] target in self?.handleMirrorAction(targetPackage: target) },
            onClipboardHistory: { [weak self] in self?.openSpotlightClipboard() },
            onHeightChange: { [weak self] height, contentHeight in
                guard let self else { return }
                if Thread.isMainThread {
                    self.resizePopover(toHeight: height, contentHeight: contentHeight)
                } else {
                    DispatchQueue.main.async { [weak self] in
                        self?.resizePopover(toHeight: height, contentHeight: contentHeight)
                    }
                }
            }
        )

        let controller = MenuBarPanelController(
            rootView: rootView,
            shadeState: shadeState,
            flightState: flightState,
            anchorButton: button,
            onStatusTitleHidden: { [weak self] hidden in
                guard let self else { return }
                self.isStatusTitleHiddenForFlight = hidden
                self.applyStatusItem()
            },
            onDidClose: { [weak self] in
                guard let self else { return }
                self.lastCloseTime = Date()
                self.noticeToast?.dismiss()
                self.noticeToast = nil
                self.menuBarPanel = nil
                self.isMountOnlyPopover = false
                self.model.isNotificationsPresented = false
                self.refreshCallPill()
            }
        )
        menuBarPanel = controller
        controller.show(
            pctText: model.batteryPct.map(String.init),
            tint: flightBatteryTint,
            allowFlight: canFlyBatteryPct
        )
        if !mountOnly {
            let toast = DetachedNoticeToastController(model: model)
            toast.attach(to: controller.window)
            noticeToast = toast
        }
    }

    private func resizePopover(toHeight height: CGFloat, contentHeight: CGFloat) {
        guard height > 0 else { return }
        menuBarPanel?.resize(toHeight: height, contentHeight: contentHeight)
    }

    private func closePopover() {
        // Debounce from close start, not didClose: rapid reopen must not race
        // the pending close callback.
        lastCloseTime = Date()
        if let menuBarPanel {
            menuBarPanel.close(
                pctText: model.batteryPct.map(String.init),
                tint: flightBatteryTint,
                allowFlight: canFlyBatteryPct
            )
            return
        }
        popover?.performClose(nil)
    }

    /// Opens the same Spotlight clipboard panel as the global clipboard hotkey.
    private func openSpotlightClipboard() {
        let controller = spotlightClipboard ?? SpotlightClipboardController(model: model)
        spotlightClipboard = controller
        closePopover()
        controller.show()
    }

    private func toggleSpotlightClipboard() {
        let controller = spotlightClipboard ?? SpotlightClipboardController(model: model)
        spotlightClipboard = controller
        if controller.isVisible {
            controller.hide()
        } else {
            closePopoverIfShown()
            controller.show()
        }
    }

    private func closePopoverIfShown() {
        guard isMenuBarPanelShown else { return }
        closePopover()
    }

    // MARK: - Global hotkeys (configurable in Settings → Shortcuts)

    private func toggleNotificationsPopover() {
        if isMenuBarPanelShown {
            if isMountOnlyPopover {
                closePopover()
                showPopover(openNotifications: true)
            } else if model.isNotificationsPresented {
                closePopover()
            } else {
                model.isNotificationsPresented = true
            }
            return
        }
        showPopover(openNotifications: true)
    }

    private func toggleMountPopover() {
        model.toggleStorageMount()
        if isMenuBarPanelShown {
            if isMountOnlyPopover {
                // Keep open so the user sees the card morph between mount/eject.
                return
            }
            closePopover()
        }
        showPopover(mountOnly: true)
    }

    private func masterHotKeyID(from event: EventRef) -> EventHotKeyID? {
        var fired = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &fired
        )
        return status == noErr ? fired : nil
    }

    private func registerMasterHotKeys() {
        guard masterHotKeyHandler == nil else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData, let event else { return noErr }
                let delegate = Unmanaged<AppDelegate>
                    .fromOpaque(userData).takeUnretainedValue()
                guard let firedID = delegate.masterHotKeyID(from: event),
                      firedID.signature == masterHotKeySignature else {
                    return OSStatus(eventNotHandledErr)
                }
                DispatchQueue.main.async { [weak delegate] in
                    guard let delegate, !delegate.model.shortcuts.isRecording else { return }
                    if let action = ShortcutAction.allCases.first(where: { hotKeyNumber(for: $0) == firedID.id }) {
                        delegate.handleHotKey(action)
                    }
                }
                return noErr
            },
            1,
            &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            &masterHotKeyHandler
        )
        if handlerStatus != noErr {
            PersistentLogStore.shared.log("master hotkey handler failed \(handlerStatus)")
        }
        refreshMasterHotKeys()
        observeShortcuts()
    }

    /// (Re)registers every configured shortcut. Called at launch and whenever
    /// the shared ShortcutStore changes; paused while a recorder captures keys.
    private func refreshMasterHotKeys() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        guard !model.shortcuts.isRecording else { return }
        var used = Set<ShortcutChord>()
        for action in ShortcutAction.allCases {
            let chord = model.shortcuts.chord(for: action)
            // Duplicate chords: only the first action registers; Settings shows a warning.
            guard used.insert(chord).inserted else { continue }
            let id = hotKeyNumber(for: action)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                chord.keyCode,
                chord.modifiers,
                EventHotKeyID(signature: masterHotKeySignature, id: id),
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs[id] = ref
            } else {
                PersistentLogStore.shared.log(
                    "hotkey \(action.rawValue) failed register=\(status) chord=\(chord.display)"
                )
            }
        }
    }

    /// Immediate, event-driven sync: any ShortcutStore change re-registers
    /// Carbon hotkeys on the next main-actor turn (no polling).
    private func observeShortcuts() {
        guard !shortcutsObserved else { return }
        shortcutsObserved = true
        withObservationTracking {
            _ = model.shortcuts.revision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.shortcutsObserved = false
                self.refreshMasterHotKeys()
                self.observeShortcuts()
            }
        }
    }

    private func handleHotKey(_ action: ShortcutAction) {
        switch action {
        case .menuBarPane:
            toggleMenuBarPane()
        case .notifications:
            toggleNotificationsPopover()
        case .mount:
            toggleMountPopover()
        case .mirror:
            // Same as the Device tab mirror tile: opens the mirror, or toggles
            // the pocket (Mirror / Remove) when Always on pocket mode is on.
            handleMirrorAction(targetPackage: nil)
        case .stream:
            toggleStreamHotkey()
        case .clipboard:
            toggleSpotlightClipboard()
        }
    }

    /// Same as the Device tab stream button: Stop while a local stream runs,
    /// else offer the Mac's current video. While the mirror window is key,
    /// ⌃⌘S stays the mirror's phone-screenshot shortcut.
    private func toggleStreamHotkey() {
        if mirrorPanel?.isPanelKeyWindow == true { return }
        if model.isLocalStreamActive {
            model.stopStream()
        } else {
            model.streamCurrentVideo()
        }
    }

    private func unregisterMasterHotKeys() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let masterHotKeyHandler {
            RemoveEventHandler(masterHotKeyHandler)
            self.masterHotKeyHandler = nil
        }
    }

    /// Right-click / Control-click on the menu bar icon: native paired-phone
    /// switcher. Selecting a row tries to link that phone over BLE; a failed
    /// lookup falls back to the normal reconnect path.
    private func showDeviceSwitcher() {
        guard let button = statusItem?.button else { return }
        if let switcher = deviceSwitcherPopover, switcher.isShown {
            switcher.performClose(nil)
            return
        }
        if isMenuBarPanelShown {
            closePopover()
        }
        let hosting = NSHostingController(
            rootView: DeviceSwitcherPanel(model: model) { [weak self] record in
                guard let self else { return }
                self.model.switchToDevice(record)
                if self.model.bluetoothOK {
                    self.closeDeviceSwitcher()
                }
            }
        )
        hosting.sizingOptions = .preferredContentSize
        hosting.view.layoutSubtreeIfNeeded()

        let switcher = NSPopover()
        switcher.behavior = .transient
        switcher.animates = true
        switcher.delegate = self
        switcher.contentViewController = hosting
        let size = hosting.view.fittingSize
        if size.width > 0, size.height > 0 {
            switcher.contentSize = size
        }
        deviceSwitcherPopover = switcher
        NSApp.activate(ignoringOtherApps: true)
        switcher.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        switcher.contentViewController?.view.window?.makeKey()
    }

    private func closeDeviceSwitcher() {
        deviceSwitcherPopover?.performClose(nil)
    }

    func applicationDidResignActive(_ notification: Notification) {
        if isMenuBarPanelShown {
            closePopover()
        }
        if deviceSwitcherPopover?.isShown == true {
            closeDeviceSwitcher()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        // Stale close of a replaced popover must not touch the current one.
        guard let closed = notification.object as? NSPopover else { return }
        if closed === deviceSwitcherPopover {
            closed.contentViewController = nil
            deviceSwitcherPopover = nil
            return
        }
        guard closed === popover else { return }
        lastCloseTime = Date()
        noticeToast?.dismiss()
        noticeToast = nil
        closed.contentViewController = nil
        popover = nil
        isMountOnlyPopover = false
        model.isNotificationsPresented = false
        refreshCallPill()
    }
}

/// Overlay image that never takes hits, so status-item clicks and the
/// file-drop surface underneath keep working.
private final class PassthroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Menu bar icon rules

/// Maps telemetry to the status-item glyph and optional title.
private enum MenuBarIconStyle {
    struct SoundNotice: Equatable {
        let symbol: String
        let title: String
        let tint: NSColor

        static let dnd = SoundNotice(symbol: "moon.fill", title: "DND", tint: .systemPurple)

        static func forRinger(_ mode: RingerMode) -> SoundNotice {
            switch mode {
            case .normal:
                return SoundNotice(symbol: "speaker.wave.2.fill", title: "Ring", tint: .systemGreen)
            case .vibrate:
                return SoundNotice(symbol: "iphone.radiowaves.left.and.right", title: "Vibrate", tint: .systemIndigo)
            case .silent:
                return SoundNotice(symbol: "speaker.slash.fill", title: "Silent", tint: .systemOrange)
            }
        }
    }

    struct Style {
        let symbol: String
        let title: String?
        let tintColor: NSColor?
        /// Native dimmed look (button.appearsDisabled) for waiting states —
        /// macOS menu-bar convention, no custom tint/animation needed.
        let dimmed: Bool
        /// Purple DND crescent overlapping the battery glyph's top-right.
        /// Only set when the glyph is the battery itself.
        let showsDndMoon: Bool

        init(
            symbol: String, title: String?, tintColor: NSColor? = nil,
            dimmed: Bool = false, showsDndMoon: Bool = false
        ) {
            self.symbol = symbol
            self.title = title
            self.tintColor = tintColor
            self.dimmed = dimmed
            self.showsDndMoon = showsDndMoon
        }
    }

    enum Motion: String {
        case pulse
    }

    /// Which status-item glyph should animate, if any. Only active scans
    /// pulse; backoff waits stay static (30fps swaps cost ~36% CPU via
    /// NSStatusItem replicant redraws — measured).
    static func motion(for model: AppModel) -> Motion? {
        guard model.bluetoothOK else { return nil }
        if model.isProbing { return .pulse }
        return nil
    }

    static func resolve(for model: AppModel) -> Style {
        guard model.bluetoothOK else {
            return Style(symbol: "bluetooth.slash", title: "BT Off", tintColor: .systemRed)
        }

        if model.isProbing {
            return Style(symbol: "dot.radiowaves.left.and.right", title: nil)
        }

        if model.isSmartAutoSync {
            switch model.smartLinkPhase {
            case .reconnecting:
                if !model.isGattConnected {
                    return Style(
                        symbol: "dot.radiowaves.left.and.right",
                        title: model.isAdbConnected ? "ADB" : nil,
                        dimmed: true
                    )
                }
            case .sleeping, .off:
                if !model.isGattConnected {
                    return Style(
                        symbol: "antenna.radiowaves.left.and.right.slash",
                        title: model.isAdbConnected ? "ADB" : nil,
                        dimmed: true
                    )
                }
            case .connected:
                break
            }
        } else if !model.isGattConnected {
            // Still useful over Wi-Fi only, so say so instead of going blank.
            return Style(
                symbol: "antenna.radiowaves.left.and.right.slash",
                title: model.isAdbConnected ? "ADB" : nil,
                dimmed: true
            )
        }

        let unread = model.isNotifForwardEnabled ? model.menuBarNotificationCount : 0

        guard model.isGattConnected else {
            return unread > 0
                ? Style(symbol: "bell.badge.fill", title: "\(unread)")
                : Style(symbol: model.menuIcon, title: nil)
        }

        let pct = model.batteryPct

        if let pct {
            let tint: NSColor? = model.isCharging ? .systemGreen : (pct <= 10 ? .systemRed : (pct <= 20 ? .systemOrange : nil))
            let title = unread > 0 ? "\(pct)% · \(unread)" : "\(pct)%"
            let isBatterySymbol = !(unread > 0 && !model.isCharging)
            let symbol = isBatterySymbol
                ? batterySymbol(for: pct, charging: model.isCharging)
                : "bell.badge.fill"
            return Style(
                symbol: symbol, title: title, tintColor: tint,
                showsDndMoon: isBatterySymbol && model.isPhoneDndOn
            )
        }

        if model.isCharging {
            return Style(
                symbol: "battery.100percent.bolt",
                title: unread > 0 ? "\(unread)" : nil,
                tintColor: .systemGreen,
                showsDndMoon: model.isPhoneDndOn
            )
        }

        return unread > 0
            ? Style(symbol: "bell.badge.fill", title: "\(unread)")
            : Style(symbol: model.menuIcon, title: nil)
    }

    /// Closest valid SF Symbol for a battery percentage.
    private static func batterySymbol(for pct: Int, charging: Bool) -> String {
        if charging {
            return "battery.100percent.bolt"
        }
        switch pct {
        case 0..<13:   return "battery.0percent"
        case 13..<38:  return "battery.25percent"
        case 38..<63:  return "battery.50percent"
        case 63..<88:  return "battery.75percent"
        default:       return "battery.100percent"
        }
    }
}

// MARK: - SF Symbol frame rendering

/// Renders scaled SF Symbol frames for the status item. Every frame
/// is a template image, so the menu bar keeps the system tint.
private enum MenuBarSymbolFrames {
    static func scaled(_ name: String, scale: CGFloat) -> NSImage? {
        guard let symbol = baseSymbol(name) else { return nil }
        return canvasImage { rect, _ in
            let size = NSSize(
                width: symbol.size.width * scale,
                height: symbol.size.height * scale
            )
            symbol.draw(in: NSRect(
                x: rect.midX - size.width / 2,
                y: rect.midY - size.height / 2,
                width: size.width,
                height: size.height
            ))
        }
    }

    private static func baseSymbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    private static func canvasImage(
        _ draw: @escaping (NSRect, CGContext) -> Void
    ) -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 20), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            draw(rect, context)
            context.restoreGState()
            return true
        }
        image.isTemplate = true
        return image
    }
}
