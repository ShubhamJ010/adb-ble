import AppKit
import SwiftUI

@MainActor
extension AppDelegate {
    #if DEBUG
    static func takeSnapshot(to path: String, hasAdb: Bool = false) {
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
    static func takeDeviceSwitcherSnapshot(to path: String, gatt: Bool) {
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
    static func takeClipSnapshot(to path: String) {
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
    static func takeSpotlightSnapshot(to path: String) {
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
    static func takeSettingsSnapshot(to path: String, pane: SettingsPane) {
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
        let view = SettingsWindowView(model: model, navigation: SettingsNavigationState(selection: pane))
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
    static func renderSpotlightSnapshot<V: View>(_ view: V, size: NSSize, to path: String) {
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

    /// Renders the macOS 27.3 Live Activity cards over the wallpaper for design review.
    #if !NO_LIVE_ACTIVITIES
    @available(macOS 27.3, *)
    static func takeLiveActivitySnapshot(to path: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        renderSnapshot(LiveActivityShowcase(), size: NSSize(width: 760, height: 1010), delay: 1.0, to: path)
    }
    #endif

    /// Renders every setup wizard step over a colorful backdrop for design review.
    static func takeSetupSnapshots(to path: String) {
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

    /// Renders the What's New window over a flat desktop-like backdrop for design review.
    static func takeWhatsNewSnapshot(to path: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        guard let release = WhatsNewStore.currentRelease(version: version) else {
            fputs("error: could not read CHANGELOG.md from the app bundle\n", stderr)
            return
        }
        let pad: CGFloat = 30
        let view = WhatsNewView(release: release, version: version)
            .shadow(color: .black.opacity(0.35), radius: 22, y: 12)
            .padding(pad)
            .background {
                ZStack {
                    Color(nsColor: NSColor(calibratedRed: 0.09, green: 0.12, blue: 0.16, alpha: 1))
                    Circle()
                        .fill(Color(nsColor: NSColor(calibratedRed: 0.15, green: 0.33, blue: 0.42, alpha: 1)))
                        .frame(width: 360, height: 360)
                        .blur(radius: 70)
                        .offset(x: 210, y: -180)
                    Circle()
                        .fill(Color(nsColor: NSColor(calibratedRed: 0.30, green: 0.20, blue: 0.38, alpha: 1)))
                        .frame(width: 300, height: 300)
                        .blur(radius: 70)
                        .offset(x: -220, y: 190)
                }
                .clipped()
            }
            .fixedSize(horizontal: true, vertical: true)
        renderSetupSnapshot(view, dark: true, to: path)
    }

    /// Snapshot window for the setup wizard over a light or dark appearance.
    static func renderSetupSnapshot<V: View>(_ view: V, dark: Bool, to path: String) {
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
    static func renderSnapshot<V: View>(_ view: V, size: NSSize, delay: TimeInterval, to path: String) {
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

    static func capture(_ window: NSWindow, fallback: NSView, to path: String) {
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
    #endif
}
