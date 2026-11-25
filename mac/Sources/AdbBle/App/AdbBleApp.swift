import AppKit
import SwiftUI

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private static var instance: AppDelegate?

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private let model = AppModel()
    private var lastCloseTime: Date = .distantPast

    static func main() {
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot"), idx + 1 < CommandLine.arguments.count {
            let outPath = CommandLine.arguments[idx + 1]
            let basicPath = outPath.replacingOccurrences(of: ".png", with: "_basic.png")
            takeSnapshot(to: basicPath, hasAdb: false)
            takeSnapshot(to: outPath, hasAdb: true)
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
        let model = AppModel()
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

        if let windowNumber = CGWindowID(exactly: window.windowNumber),
           let cgImage = CGWindowListCreateImage(.null, .optionIncludingWindow, windowNumber, [.boundsIgnoreFraming, .bestResolution]) {
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
                window.orderOut(nil)
                return
            }
        }

        guard let bitmap = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
            window.orderOut(nil)
            return
        }
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            window.orderOut(nil)
            return
        }
        try? png.write(to: URL(fileURLWithPath: path))
        window.orderOut(nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        self.statusItem = item

        observeMenuIcon()
        setupDistributedNotifications()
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
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            switch url.host {
            case "pull":
                model.pullClipboard()
            case "push":
                model.pushClipboard()
            case "refresh":
                model.refreshClipboard()
            default:
                break
            }
        }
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

    /// Menu bar treatment:
    /// - charging / on battery: battery glyph + percentage (plus `· unread` with bell.badge when unread BLE alerts > 0)
    /// - Basic BLE without battery telemetry + unread BLE alerts: bell.badge + unread count
    /// - no telemetry yet: the connection glyph only
    private func applyStatusItem() {
        guard let button = statusItem?.button else { return }
        let style = MenuBarIconStyle.resolve(for: model)

        var image = NSImage(systemSymbolName: style.symbol, accessibilityDescription: "ADB BLE")
        if let tint = style.tintColor {
            let config = NSImage.SymbolConfiguration(paletteColors: [tint])
            image = image?.withSymbolConfiguration(config)
            image?.isTemplate = false
        } else {
            image?.isTemplate = true
        }
        button.image = image
        button.imagePosition = .imageLeading

        if let title = style.title {
            var attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                .baselineOffset: 0.5,
            ]
            if let tint = style.tintColor {
                attrs[.foregroundColor] = tint
            }
            button.attributedTitle = NSAttributedString(string: title, attributes: attrs)
        } else {
            button.attributedTitle = NSAttributedString()
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if let popover = self.popover, popover.isShown {
            closePopover()
            return
        }
        if Date().timeIntervalSince(lastCloseTime) < 0.2 {
            return
        }
        showPopover()
    }

    private func showPopover() {
        guard let button = statusItem?.button else { return }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: MenuBarView(model: model))

        self.popover = popover
        if model.selectedTab == .alerts {
            model.clearMenuBarAlerts()
        }
        model.refreshDeviceMetrics()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func closePopover() {
        popover?.performClose(nil)
        popover?.contentViewController = nil
        popover = nil
    }

    func popoverDidClose(_ notification: Notification) {
        lastCloseTime = Date()
        popover?.contentViewController = nil
        popover = nil
    }
}

// MARK: - Menu bar icon rules

/// Maps telemetry to the status-item glyph and optional title.
private enum MenuBarIconStyle {
    struct Style {
        let symbol: String
        let title: String?
        let tintColor: NSColor?

        init(symbol: String, title: String?, tintColor: NSColor? = nil) {
            self.symbol = symbol
            self.title = title
            self.tintColor = tintColor
        }
    }

    static func resolve(for model: AppModel) -> Style {
        guard model.bluetoothOK else {
            return Style(symbol: "bluetooth.slash", title: "BT Off", tintColor: .systemRed)
        }

        if model.isSmartAutoSync {
            switch model.smartLinkPhase {
            case .reconnecting:
                return Style(symbol: "arrow.triangle.2.circlepath", title: "Syncing…")
            case .sleeping, .off:
                if !model.isGattConnected {
                    return Style(symbol: "antenna.radiowaves.left.and.right.slash", title: nil)
                }
            case .connected:
                break
            }
        } else if !model.isGattConnected && !model.isAdbConnected {
            return Style(symbol: "antenna.radiowaves.left.and.right.slash", title: nil)
        }

        let unread = model.isNotifForwardEnabled ? model.menuBarAlertCount : 0

        guard model.isAdbConnected else {
            return unread > 0
                ? Style(symbol: "bell.badge.fill", title: "\(unread)")
                : Style(symbol: model.menuIcon, title: nil)
        }

        let pct = model.batteryPct

        if let pct {
            let tint: NSColor? = model.isCharging ? .systemGreen : (pct <= 10 ? .systemRed : (pct <= 20 ? .systemOrange : nil))
            let title = unread > 0 ? "\(pct)% · \(unread)" : "\(pct)%"
            let symbol = (unread > 0 && !model.isCharging)
                ? "bell.badge.fill"
                : batterySymbol(for: pct, charging: model.isCharging)
            return Style(symbol: symbol, title: title, tintColor: tint)
        }

        if model.isCharging {
            return Style(symbol: "battery.100percent.bolt", title: unread > 0 ? "\(unread)" : nil, tintColor: .systemGreen)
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
