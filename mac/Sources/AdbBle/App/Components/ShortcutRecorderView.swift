import AppKit
import Carbon.HIToolbox
import Observation
import SwiftUI

/// One recording session for a key recorder. It owns the local event monitor
/// and is held by the view through `@State`, so releasing the Settings view
/// tree also releases the session and removes the monitor in `deinit`.
@Observable
final class ShortcutRecorderSession {
    let store: ShortcutStore
    let target: ShortcutTarget
    private(set) var isRecording = false
    private(set) var needsModifier = false
    @ObservationIgnored private var monitor: Any?

    init(store: ShortcutStore, target: ShortcutTarget) {
        self.store = store
        self.target = target
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        if isRecording {
            store.isRecording = false
        }
    }

    /// Modifier keys only change modifier state; they never form a chord.
    private static let modifierKeyCodes: Set<UInt16> = [
        UInt16(kVK_Command), UInt16(kVK_RightCommand),
        UInt16(kVK_Shift), UInt16(kVK_RightShift),
        UInt16(kVK_Option), UInt16(kVK_RightOption),
        UInt16(kVK_Control), UInt16(kVK_RightControl),
        UInt16(kVK_CapsLock), UInt16(kVK_Function)
    ]

    /// Starts listening. Clicking while already listening is ignored, so the
    /// recorder never restarts and drops keys already pressed.
    func start() {
        guard !isRecording else { return }
        needsModifier = false
        isRecording = true
        store.isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard isRecording else { return event }
        // Only a real key press with at least one modifier saves a shortcut.
        guard event.type == .keyDown, !Self.modifierKeyCodes.contains(event.keyCode) else {
            return event.type == .flagsChanged ? event : nil
        }
        if event.keyCode == UInt16(kVK_Escape) {
            DispatchQueue.main.async { [weak self] in self?.stop() }
            return nil
        }
        if event.isARepeat {
            return nil
        }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let chord = ShortcutChord(
            keyCode: UInt32(event.keyCode),
            modifiers: ShortcutChord.carbonModifiers(from: flags)
        )
        guard chord.hasModifier else {
            needsModifier = true
            return nil
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRecording else { return }
            self.store.set(chord, for: self.target)
            self.stop()
        }
        return nil
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        if isRecording {
            isRecording = false
            store.isRecording = false
        }
        needsModifier = false
    }
}

/// Loop-style key recorder: shows the current chord on a keycap, and on click
/// captures the next key combination with a local event monitor. Global
/// hotkeys pause while recording (`ShortcutStore.isRecording`) so the pressed
/// combination lands here instead of firing the old action.
struct ShortcutRecorderButton: View {
    @Bindable var store: ShortcutStore
    let target: ShortcutTarget

    @State private var session: ShortcutRecorderSession
    @State private var isHovered = false

    init(store: ShortcutStore, target: ShortcutTarget) {
        self.store = store
        self.target = target
        _session = State(initialValue: ShortcutRecorderSession(store: store, target: target))
    }

    private var isRecording: Bool { session.isRecording }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
    }

    var body: some View {
        Button {
            session.start()
        } label: {
            HStack(spacing: 6) {
                if isRecording {
                    Text(session.needsModifier ? "Add ⌃ ⌥ ⇧ or ⌘" : "Press keys…")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(session.needsModifier ? Color.orange : Color.accentColor)
                        .lineLimit(1)
                } else {
                    Text(store.chord(for: target).display)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary.opacity(0.94))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 11)
            .frame(minWidth: 74, minHeight: 28)
            .background(
                shape.fill(
                    isRecording
                        ? Color.accentColor.opacity(0.14)
                        : Color.primary.opacity(isHovered ? 0.09 : 0.055)
                )
            )
            .overlay(
                shape.strokeBorder(
                    isRecording
                        ? Color.accentColor.opacity(0.8)
                        : Color.primary.opacity(isHovered ? 0.18 : 0.10),
                    lineWidth: isRecording ? 1.2 : 0.8
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Click, then press a new key combination with ⌃ ⌥ ⇧ or ⌘. Esc cancels.")
        .accessibilityLabel("\(target.title) shortcut")
        .accessibilityValue(store.chord(for: target).display)
        .accessibilityHint("Press to record a new key combination")
        .onDisappear {
            session.stop()
        }
    }
}

/// Settings row for one shortcut (global or mirror-window): title, description
/// or conflict note, reset button when customized, and the recorder keycap.
struct ShortcutSettingRow: View {
    @Bindable var store: ShortcutStore
    let target: ShortcutTarget

    init(store: ShortcutStore, action: ShortcutAction) {
        self.store = store
        self.target = .global(action)
    }

    init(store: ShortcutStore, mirrorAction: MirrorShortcutAction) {
        self.store = store
        self.target = .mirror(mirrorAction)
    }

    private var conflicts: [String] {
        store.conflictTitles(for: target)
    }

    private var subtitle: String {
        guard !conflicts.isEmpty else { return target.subtitle }
        let names = conflicts.joined(separator: ", ")
        return "Also used by \(names). Only the first one fires."
    }

    var body: some View {
        SettingRow(title: target.title, subtitle: subtitle) {
            HStack(spacing: 6) {
                if !conflicts.isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                        .help("This key combination is also assigned to \(conflicts.joined(separator: ", "))")
                }
                if !store.isDefault(target) {
                    Button {
                        store.reset(target)
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Reset to \(target.defaultChord.display)")
                    .accessibilityLabel("Reset \(target.title) shortcut")
                }
                ShortcutRecorderButton(store: store, target: target)
            }
        }
    }
}
