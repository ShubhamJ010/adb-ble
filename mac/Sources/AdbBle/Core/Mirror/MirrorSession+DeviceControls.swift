import AppKit
import CoreVideo
import Darwin
import Foundation

extension MirrorSession {
    static func macScreenshotDirectory(
        suite: UserDefaults? = UserDefaults(suiteName: "com.apple.screencapture"),
        fileManager: FileManager = .default
    ) -> URL {
        if let raw = suite?.string(forKey: "location")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
        }
        return (try? fileManager.url(
            for: .desktopDirectory, in: .userDomainMask, appropriateFor: nil, create: false))
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
    }

    /// Writes `png` to `directory` (default macOS screenshot location) as
    /// "Screenshot <date>.png", numbering collisions in the same second.
    static func writeScreenshot(
        _ png: Data, directory: URL? = nil, date: Date = Date()
    ) throws -> URL {
        let dir = directory ?? macScreenshotDirectory()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "Screenshot \(formatter.string(from: date))"
        var url = dir.appendingPathComponent("\(base).png")
        var n = 2
        while true {
            // O_EXCL makes the name claim atomic across rapid captures.
            let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            if fd >= 0 {
                let wrote = png.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Bool in
                    guard let baseAddress = buf.baseAddress else { return true }
                    var offset = 0
                    while offset < buf.count {
                        let count = Darwin.write(
                            fd, baseAddress.advanced(by: offset), buf.count - offset)
                        if count < 0 {
                            if errno == EINTR { continue }
                            return false
                        }
                        offset += count
                    }
                    return true
                }
                Darwin.close(fd)
                if wrote { return url }
                try? FileManager.default.removeItem(at: url)
                throw CocoaError(.fileWriteUnknown)
            }
            guard errno == EEXIST else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            url = dir.appendingPathComponent("\(base) \(n).png")
            n += 1
        }
    }

    func pressMediaKey(_ keycode: Int, label: String) {
        guard phase == .live, let engine else { return }
        PersistentLogStore.shared.log("mirror · \(label)")
        sendKeyPress(engine: engine, keycode: keycode)
    }

    /// Down + synthetic repeat + up. The server stamps the first down with
    /// eventTime == downTime, which this Android build drops for
    /// volume/power keys (verified on device: lone down/up pairs never
    /// adjust volume; the repeat down counts exactly once per press).
    func sendKeyPress(engine: ScrcpyStreamEngine, keycode: Int) {
        engine.sendKey(action: 0, keycode: keycode, repeatCount: 0, metaState: 0)
        engine.sendKey(action: 0, keycode: keycode, repeatCount: 1, metaState: 0)
        engine.sendKey(action: 1, keycode: keycode, repeatCount: 0, metaState: 0)
    }

    /// Wake sleeping phone via Android KEYCODE_WAKEUP (224); idempotent if awake.
    func wakeDevice() {
        guard phase == .live, let engine else { return }
        let now = Date()
        guard now.timeIntervalSince(lastWakeAt) >= 1.0 else { return }
        lastWakeAt = now
        PersistentLogStore.shared.log("mirror · wake device")
        sendKeyPress(engine: engine, keycode: 224)
    }

    /// Re-asserts display power off (debounced) or restores normal power on live mirror.
    func setDisplayPower(on: Bool, after delay: TimeInterval = 0) {
        displayPowerWork?.cancel()
        displayPowerWork = nil
        guard phase == .live else { return }
        if delay > 0 {
            let work = DispatchWorkItem { [weak self] in
                self?.displayPowerWork = nil
                self?.applyDisplayPower(on: on)
            }
            displayPowerWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            applyDisplayPower(on: on)
        }
    }

    func applyDisplayPower(on: Bool) {
        guard phase == .live, let engine, singleAppPackage == nil else { return }
        if !on {
            let now = Date()
            guard now.timeIntervalSince(lastDisplayOffAt) >= 1.0 else { return }
            lastDisplayOffAt = now
        }
        engine.setDisplayPower(on: on)
    }

    /// Restore or hide the phone's soft IME while the mirror stays warm.
    func setSoftKeyboardVisible(_ visible: Bool) {
        guard phase == .live, let engine, singleAppPackage == nil else { return }
        engine.setSoftKeyboardVisible(visible)
    }

    func detachSingleAppKeyboard() {
        pressedKeys.removeAll()
        capsSent = false
        engine?.detachSingleAppKeyboard()
    }

    /// Notification shade / quick settings (⌥E toggle, then E within 1s).
    /// Via `cmd statusbar`: protocol types 5/7 reach the server handler
    /// but OxygenOS/Android 14 silently ignores its reflection call
    /// (verified on device; cmd works, `expand-settings` = quick tiles).
    func expandNotifications() {
        guard phase == .live, let serial = serial() else { return }
        PersistentLogStore.shared.log("mirror · shade expand")
        Task { [adb] in _ = try? await adb.shell(["cmd statusbar expand-notifications"], serial: serial) }
    }

    func expandQuickSettings() {
        guard phase == .live, let serial = serial() else { return }
        PersistentLogStore.shared.log("mirror · quick settings expand")
        Task { [adb] in _ = try? await adb.shell(["cmd statusbar expand-settings"], serial: serial) }
    }

    func collapsePanels() {
        guard phase == .live, let serial = serial() else { return }
        PersistentLogStore.shared.log("mirror · shade collapse")
        Task { [adb] in _ = try? await adb.shell(["cmd statusbar collapse"], serial: serial) }
    }

    /// Modifier press/release (flagsChanged): re-send the report with the
    /// new modifier byte so no modifier sticks on the phone UHID device.
    func handleModifierFlags(_ modifiers: NSEvent.ModifierFlags) {
        guard phase == .live, let engine else { return }
        syncCaps(engine: engine, modifiers: modifiers)
        sendHidReport(engine: engine, modifiers: modifiers, currentKey: nil)
    }

    /// Android caps state is a toggle on its side; when Mac caps differs,
    /// tap the Caps Lock usage once to flip it into sync.
    func syncCaps(engine: ScrcpyStreamEngine, modifiers: NSEvent.ModifierFlags) {
        let capsOn = modifiers.contains(.capsLock)
        guard capsOn != capsSent else { return }
        capsSent = capsOn
        engine.sendHidReport(MirrorKeyboard.hidReport(modifierByte: 0, usages: [57]))
    }

    /// Modifier byte for Enter/Return. Full-display mirror on the locked
    /// Keyguard sends plain Enter (`0`) to submit PIN/password reliably;
    /// single-app mirror on a virtual display is never Keyguard, so it always
    /// follows `MirrorKeyboard` chat semantics (plain/⌘Enter = send `0x01`,
    /// ⇧Enter = newline `0`).
    static func enterModifierByte(
        modifiers: NSEvent.ModifierFlags,
        isLocked: Bool,
        isSingleApp: Bool
    ) -> UInt8 {
        if isLocked && !isSingleApp { return 0 }
        return MirrorKeyboard.modifierByte(from: modifiers, for: 0x24)
    }

    func sendHidReport(
        engine: ScrcpyStreamEngine,
        modifiers: NSEvent.ModifierFlags,
        currentKey: UInt16?
    ) {
        let byte: UInt8
        if let currentKey {
            if MirrorKeyboard.isEnterKey(currentKey) {
                byte = Self.enterModifierByte(
                    modifiers: modifiers,
                    isLocked: isLocked(),
                    isSingleApp: singleAppPackage != nil)
            } else {
                byte = MirrorKeyboard.modifierByte(from: modifiers, for: currentKey)
            }
        } else {
            byte = MirrorKeyboard.modifierByte(from: modifiers)
        }
        let commandHeld = modifiers.contains(.command)
        let usages = pressedKeys
            .compactMap { MirrorKeyboard.hidUsage(for: $0, commandHeld: commandHeld) }
            .sorted()
        engine.sendHidReport(MirrorKeyboard.hidReport(modifierByte: byte, usages: usages))
    }

    func updateLockedTypedCount(
        macKeyCode: UInt16,
        usage: UInt8,
        modifiers: NSEvent.ModifierFlags
    ) {
        if MirrorKeyboard.isEnterKey(macKeyCode) {
            lockedTypedCount = 0
        } else if macKeyCode == 0x33 { // Backspace
            lockedTypedCount = max(0, lockedTypedCount - 1)
        } else if !modifiers.contains(.command),
                  !modifiers.contains(.control),
                  !modifiers.contains(.option),
                  (4...39).contains(usage) || (44...56).contains(usage) {
            lockedTypedCount = min(32, lockedTypedCount + 1)
        }
    }

    func updateBlackFrameState(for buffer: CVPixelBuffer, run: UUID) {
        // Streak already decided (secure, or ADB-cleared dark UI): tier-1
        // every frame plus a throttled dense scan spots the streak ending
        // even on screens whose content the sparse grid points miss.
        if isBlackFrame || blackSuppressed {
            let now = Date()
            let due = now.timeIntervalSince(lastStreakCheckAt) >= 0.5
            if due { lastStreakCheckAt = now }
            guard Self.hasVisibleContent(buffer, dense: false)
                || (due && Self.hasVisibleContent(buffer, dense: true)) else { return }
            blackFrameWork?.cancel()
            blackFrameWork = nil
            resetBlackDetection()
            lockedTypedCount = 0
            return
        }
        if Self.isFrameBlack(buffer) {
            guard blackFrameWork == nil, !blackConfirmPending else { return }
            blackConfirmPending = true
            let streak = blackStreak
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.runID == run, self.blackStreak == streak else { return }
                self.blackFrameWork = nil
                // Locked PIN screens are black by design; the lock state
                // (CB07) already proves it, no ADB round-trip needed.
                if self.isLocked() {
                    self.blackConfirmPending = false
                    self.isBlackFrame = true
                    return
                }
                guard let serial = self.serial() else {
                    self.blackConfirmPending = false
                    self.isBlackFrame = true
                    return
                }
                // Unlocked + heuristic-black: one on-device check decides.
                // Dark apps (ChatGPT/X) are pure black in the middle with
                // live UI only at the edges, which no sampling grid can
                // fully rule out (dark video, OLED black screens).
                let adb = self.adb
                let targetPackage = self.singleAppPackage
                self.blackConfirmTask = Task { @MainActor [weak self] in
                    let secure = await Self.focusedWindowIsSecure(
                        adb: adb, serial: serial, targetPackage: targetPackage)
                    guard let self, self.runID == run, self.blackStreak == streak else { return }
                    self.blackConfirmPending = false
                    self.blackConfirmTask = nil
                    // Unknown (ADB hiccup) fails open: a secure surface is
                    // black either way (overlay is only a label), while a
                    // wrong Private Screen hides a normal app entirely.
                    if secure == true {
                        self.isBlackFrame = true
                    } else {
                        self.blackSuppressed = true
                    }
                }
            }
            blackFrameWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        } else {
            blackFrameWork?.cancel()
            blackFrameWork = nil
            resetBlackDetection()
            lockedTypedCount = 0
        }
    }

    /// One-shot prime-truth check: does the focused window carry
    /// FLAG_SECURE? Grepped on-device so the dump stays far under the
    /// pipe limits in `AdbRunner`. Nil when the answer is unknown.
    static func focusedWindowIsSecure(
        adb: AdbRunning,
        serial: String,
        targetPackage: String? = nil
    ) async -> Bool? {
        let focusSelect: String
        if let targetPackage {
            focusSelect = "grep \"mCurrentFocus=Window\" | grep -m1 \" \(targetPackage)/\""
        } else {
            focusSelect = "grep -m1 \"mCurrentFocus=Window\""
        }
        let command = "F=$(dumpsys window 2>/dev/null | \(focusSelect) | cut -d{ -f2 | cut -d' ' -f1); "
            + "if [ -z \"$F\" ]; then echo unknown; else "
            + "dumpsys window windows 2>/dev/null | awk -v t=\"Window{$F\" "
            + "'/^  Window #/{b=index($0,t)>0} b && /fl=/{print; exit}'; fi"
        guard let output = try? await adb.shell([command], serial: serial) else { return nil }
        return focusedWindowSecure(flagsOutput: output)
    }

    /// Parses the focused window's `fl=` token list. Nil when no flags
    /// line came back (unknown — caller decides the fallback).
    static func focusedWindowSecure(flagsOutput output: String) -> Bool? {
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("fl=") {
                return trimmed.split(separator: " ").contains("SECURE")
            }
        }
        return nil
    }

    /// True when no sampled pixel rises above black. Tier 1 is a sparse
    /// edge-weighted grid (35 points, early exit); tier 2 — only reached
    /// when tier 1 sees nothing — is a stride-6 scan of the whole frame.
    /// Pure-black frames pay ~70k byte reads at 1080x2400, sub-millisecond,
    /// and decided streaks skip tier 2 entirely (see state machine above).
    static func isFrameBlack(_ buffer: CVPixelBuffer) -> Bool {
        !hasVisibleContent(buffer, dense: true)
    }

}
