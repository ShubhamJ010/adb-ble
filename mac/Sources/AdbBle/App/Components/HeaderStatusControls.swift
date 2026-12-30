import AppKit
import Observation
import SwiftUI

/// Four header controls (Settings, ADB, Bluetooth, Quit) that collapse into a
/// neat row of 4 status dots and smoothly bloom into 26×26 icon buttons on
/// hover, focus, or tap.
///
/// Uses stable button identities (property animation rather than swapping
/// views) so each dot morphs into its own button. First click/tap on the
/// collapsed cluster only expands it (does not accidentally trigger an action),
/// and the cluster stays expanded while any header popover is open.
struct HeaderStatusControls: View {
    @Bindable var model: AppModel
    @State private var showAdbInfo = false
    @State private var showGattInfo = false
    @State private var showQuitConfirmation = false
    @State private var isHovered = false
    @State private var isQuitHovered = false
    @State private var isTouchRevealed = false
    @State private var isExpanded = false
    @State private var collapseWork: DispatchWorkItem?
    @FocusState private var focusedControl: FocusTarget?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private enum FocusTarget: Hashable {
        case settings
        case adb
        case gatt
        case quit
    }

    private let settingsTint = Color(red: 0.72, green: 0.75, blue: 0.80)

    private var anyPopoverOpen: Bool {
        showAdbInfo || showGattInfo || showQuitConfirmation
    }

    private var shouldStayExpanded: Bool {
        isHovered || isTouchRevealed || anyPopoverOpen || focusedControl != nil
    }

    private var expandAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.78)
    }

    var body: some View {
        let dotSize: CGFloat = 12
        let buttonSize: CGFloat = 26
        let currentSize = isExpanded ? buttonSize : dotSize
        let currentSpacing: CGFloat = isExpanded ? 6 : 6

        ZStack(alignment: .trailing) {
            GlassGroup(spacing: currentSpacing) {
                HStack(spacing: currentSpacing) {
                    settingsControl(size: currentSize)
                    AdbButton(
                        model: model,
                        isPopoverPresented: $showAdbInfo,
                        isExpanded: isExpanded,
                        size: currentSize
                    )
                    .focused($focusedControl, equals: .adb)
                    gattControl(size: currentSize)
                    quitControl(size: currentSize)
                }
            }
            .animation(expandAnimation, value: isExpanded)
            .allowsHitTesting(isExpanded)

            // First tap/click on the collapsed dots only reveals the controls
            // without triggering whichever button sits underneath.
            Button {
                isTouchRevealed = true
                setExpanded(true)
            } label: {
                Color.clear
                    .frame(width: 78, height: 28)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!isExpanded)
            .accessibilityHidden(isExpanded)
            .help("Show status controls")
            .accessibilityLabel("Status controls")
            .accessibilityValue(collapsedAccessibilityValue)
            .accessibilityHint("Expands Settings, ADB, Bluetooth, and Quit controls")
        }
        .frame(width: 122, height: 26, alignment: .trailing)
        .onHover { hovering in
            isHovered = hovering
            syncExpansion()
        }
        .onChange(of: anyPopoverOpen) { _, _ in syncExpansion() }
        .onChange(of: focusedControl) { _, _ in syncExpansion() }
        .onChange(of: isTouchRevealed) { _, _ in syncExpansion() }
        .onKeyPress(.escape) {
            guard isExpanded && !anyPopoverOpen else { return .ignored }
            isTouchRevealed = false
            focusedControl = nil
            setExpanded(false)
            return .handled
        }
        .onDisappear {
            collapseWork?.cancel()
            collapseWork = nil
        }
    }

    private func syncExpansion() {
        collapseWork?.cancel()
        collapseWork = nil
        if shouldStayExpanded {
            setExpanded(true)
        } else {
            let work = DispatchWorkItem {
                if !shouldStayExpanded {
                    setExpanded(false)
                }
            }
            collapseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
        }
    }

    private func setExpanded(_ expanded: Bool) {
        guard isExpanded != expanded else { return }
        if !expanded {
            isQuitHovered = false
        }
        if let anim = expandAnimation {
            withAnimation(anim) {
                isExpanded = expanded
            }
        } else {
            isExpanded = expanded
        }
    }

    private var collapsedAccessibilityValue: String {
        let adb = model.device.isAdbConnected ? "ADB connected" : "ADB disconnected"
        let bt: String
        if !model.link.bluetoothOK {
            bt = "Bluetooth off"
        } else if model.link.isGattConnected {
            bt = "Bluetooth connected"
        } else {
            bt = "Bluetooth disconnected"
        }
        return "\(adb), \(bt)"
    }

    private func dotChrome(tint: Color, active: Bool) -> some View {
        Circle()
            .fill(tint.opacity(active ? 0.92 : 0.45))
            .overlay(
                Circle().strokeBorder(Color.primary.opacity(reduceTransparency ? 0.35 : 0.16), lineWidth: 0.75)
            )
    }

    private func settingsControl(size: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: isExpanded ? 8 : size / 2, style: .continuous)
        return Button {
            model.onOpenSettings?()
        } label: {
            ZStack {
                if isExpanded {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(settingsTint)
                        .transition(.opacity)
                } else {
                    dotChrome(tint: settingsTint, active: true)
                        .transition(.opacity)
                }
            }
            .frame(width: size, height: size)
            .contentShape(shape)
            .liquidGlass(
                tint: settingsTint,
                tintOpacity: isExpanded ? 0.18 : 0.0,
                interactive: isExpanded,
                in: shape
            )
        }
        .buttonStyle(.plain)
        .focused($focusedControl, equals: .settings)
        .help("Settings")
        .accessibilityLabel("Settings")
        .accessibilityHidden(!isExpanded)
    }

    private var gattIcon: String {
        if model.link.isGattConnected { return "checkmark.circle.fill" }
        if !model.link.bluetoothOK { return "bluetooth.slash" }
        if model.settings.isSmartAutoSync { return "antenna.radiowaves.left.and.right.slash" }
        return "antenna.radiowaves.left.and.right"
    }

    private var gattIconOpacity: Double {
        (!model.link.isGattConnected && model.link.bluetoothOK && !model.settings.isSmartAutoSync) ? 0.55 : 1.0
    }

    private func gattControl(size: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: isExpanded ? 8 : size / 2, style: .continuous)
        return Button {
            showGattInfo.toggle()
        } label: {
            ZStack {
                if isExpanded {
                    Image(systemName: gattIcon)
                        .opacity(gattIconOpacity)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(gattIconColor)
                        .symbolReplaceTransition()
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.70),
                            value: gattIcon
                        )
                        .transition(.opacity)
                } else {
                    dotChrome(
                        tint: gattIconColor,
                        active: model.link.isGattConnected || !model.link.bluetoothOK
                    )
                    .transition(.opacity)
                }
            }
            .frame(width: size, height: size)
            .contentShape(shape)
            .liquidGlass(
                tint: gattIconColor,
                tintOpacity: isExpanded ? (!model.link.bluetoothOK ? 0.28 : 0.20) : 0.0,
                interactive: isExpanded,
                in: shape
            )
        }
        .buttonStyle(.plain)
        .focused($focusedControl, equals: .gatt)
        .help(gattHelpText)
        .accessibilityLabel("Phone Bluetooth")
        .accessibilityValue(gattHelpText)
        .accessibilityHidden(!isExpanded)
        .popover(isPresented: $showGattInfo, arrowEdge: .bottom) {
            GattInfoPopover(model: model)
        }
    }

    /// Blue marks the GATT control whenever the radio is usable; red blocks it.
    private var gattIconColor: Color {
        if !model.link.bluetoothOK { return .red }
        return .blue
    }

    private var gattHelpText: String {
        if !model.link.bluetoothOK { return "Mac Bluetooth is off" }
        if model.link.isGattConnected { return "Phone Bluetooth connected" }
        if model.settings.isSmartAutoSync { return "Phone Bluetooth disconnected" }
        return "Phone Bluetooth"
    }

    private var quitIsHighlighted: Bool {
        isQuitHovered || showQuitConfirmation
    }

    private func quitControl(size: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: isExpanded ? 8 : size / 2, style: .continuous)
        return Button {
            showQuitConfirmation.toggle()
        } label: {
            ZStack {
                if isExpanded {
                    Image(systemName: "power")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(quitIsHighlighted ? Color.red : Color.secondary)
                        .transition(.opacity)
                } else {
                    dotChrome(tint: .red, active: false)
                        .opacity(0.85)
                        .transition(.opacity)
                }
            }
            .frame(width: size, height: size)
            .contentShape(shape)
            .liquidGlass(
                tint: (isExpanded && quitIsHighlighted) ? .red : nil,
                tintOpacity: isExpanded ? (quitIsHighlighted ? 0.28 : 0.14) : 0.0,
                interactive: isExpanded,
                in: shape
            )
        }
        .buttonStyle(.plain)
        .focused($focusedControl, equals: .quit)
        .onHover { hovering in
            isQuitHovered = isExpanded && hovering
        }
        .keyboardShortcut("q", modifiers: .command)
        .help("Quit")
        .accessibilityLabel("Quit")
        .accessibilityHint("Shows confirmation before quitting ADB BLE")
        .accessibilityHidden(!isExpanded)
        .popover(isPresented: $showQuitConfirmation, arrowEdge: .bottom) {
            quitPopover
        }
    }

    private var quitPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                LiquidGlassCircleSymbolBadge(
                    systemImage: "power",
                    tint: .red,
                    size: 34,
                    symbolSize: 14,
                    symbolWeight: .bold,
                    tintOpacity: 0.24,
                    trigger: true
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text("Quit ADB BLE?")
                        .font(.system(size: 13, weight: .bold))
                    Text("The app and active links will stop.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button("Cancel") {
                    showQuitConfirmation = false
                }
                .buttonStyle(FlowActionButtonStyle(tint: .secondary, isLarge: true))
                .frame(maxWidth: .infinity)
                .keyboardShortcut(.cancelAction)

                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(FlowActionButtonStyle(tint: .red, isLarge: true))
                .frame(maxWidth: .infinity)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
        .frame(width: 220)
    }
}
