import AppKit
import Darwin
import Foundation

extension MirrorSession {
    func restorePendingDeviceState() {
        let needsRotation = forcedRotation != nil || defaults.bool(forKey: Self.rotationDirtyKey)
        let needsIme = defaults.string(forKey: ScrcpyStreamEngine.imeRestoreKey) != nil
        guard needsRotation || needsIme else { return }
        forcedRotation = nil
        rotationGeneration &+= 1
        let gen = rotationGeneration
        guard let serial = serial() else { return }
        let adb = self.adb
        let defaults = self.defaults
        let priorAutoRotate = defaults.string(forKey: Self.priorAutoRotateKey)
        Task { @MainActor [weak self] in
            if needsRotation {
                var cmd = "cmd window set-ignore-orientation-request false; cmd window user-rotation free"
                if priorAutoRotate == "0" {
                    cmd += "; settings put system accelerometer_rotation 0"
                }
                do {
                    _ = try await adb.shell([cmd], serial: serial)
                    if let self, self.rotationGeneration == gen {
                        self.defaults.set(false, forKey: Self.rotationDirtyKey)
                        self.defaults.removeObject(forKey: Self.priorAutoRotateKey)
                    }
                } catch {
                    // Leave rotationDirtyKey = true so the next ADB connect retries.
                }
            }
            if needsIme {
                await ScrcpyStreamEngine.restorePendingIme(adb: adb, serial: serial, defaults: defaults)
            }
        }
    }

    func stop() {
        startWhenReady = false
        startupRetryUsed = false
        restorePendingDeviceState()
        runID = UUID()
        clearRunState()
        locateTask?.cancel()
        locateTask = nil
        switch phase {
        case .checking:
            // Locate was cancelled: fall back to the last known install state.
            phase = hasLocated && install == nil ? .needsScrcpy : .idle
        case .needsScrcpy:
            break
        default:
            phase = .idle
        }
    }

    func restart() {
        let target = singleAppPackage ?? requestedSingleAppPackage
        stop()
        requestedSingleAppPackage = target
        start()
    }

    // MARK: - Native clipboard (while live, sole owner — ADR-0014)

    /// Phone -> Mac: server autosync reports every phone copy. The echo
    /// guard drops our own Mac->phone sets bouncing back.
    func applyPhoneClipboard(_ text: String) {
        guard phase == .live || phase == .starting else { return }
        // Trimmed up front: the BLE watcher trims too, so its bounce-back
        // of this same clip must hit the echo guard, not re-send trimmed.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed != mirrorClipSent, trimmed != mirrorClipReceived else { return }
        mirrorClipReceived = trimmed
        phoneClipboard(trimmed)
    }

    /// Mac -> phone. Non-paste sends dedup against both directions; a ⌘V
    /// intercept always sends (paste=true must still trigger the paste).
    func sendMacClipboard(_ text: String, paste: Bool = false) {
        guard phase == .live || phase == .starting, let engine, !text.isEmpty else { return }
        if !paste, text == mirrorClipSent || text == mirrorClipReceived { return }
        mirrorClipSent = text
        engine.sendClipboard(text: text, paste: paste)
    }

    static func pasteboardImage(from pasteboard: NSPasteboard) -> (Data, String)? {
        if let data = pasteboard.data(forType: .png), !data.isEmpty {
            return (data, "image/png")
        }
        if let data = pasteboard.data(forType: .tiff), !data.isEmpty {
            return (data, "image/tiff")
        }
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] {
            for url in urls {
                if let image = imageFileData(from: url) { return image }
            }
        }
        return nil
    }

    static func imageFileData(from url: URL) -> (Data, String)? {
        let ext = url.pathExtension.lowercased()
        let mime: String
        switch ext {
        case "png": mime = "image/png"
        case "jpg", "jpeg": mime = "image/jpeg"
        case "webp": mime = "image/webp"
        case "gif": mime = "image/gif"
        case "tif", "tiff": mime = "image/tiff"
        case "heic", "heif": mime = "image/heic"
        default: return nil
        }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return (data, mime)
    }

    func pasteImage(_ data: Data, mimeType: String) {
        guard phase == .live, let engine else { return }
        let upload = onPasteImage
        Task { @MainActor [weak self, weak engine] in
            guard await upload(data, mimeType), let self, self.phase == .live, let engine else { return }
            // shortcut: server returns 200 before ioExecutor finishes setPrimaryClip; wait briefly for clip write.
            try? await Task.sleep(for: .milliseconds(150))
            guard self.phase == .live else { return }
            // Ctrl+V (KEYCODE_V + META_CTRL_ON | META_CTRL_LEFT_ON): WhatsApp ignores bare KEYCODE_PASTE (279) for image clips.
            let ctrl: Int32 = 0x1000 | 0x2000
            engine.sendKey(action: 0, keycode: 50, repeatCount: 0, metaState: ctrl)
            engine.sendKey(action: 1, keycode: 50, repeatCount: 0, metaState: ctrl)
        }
    }

    // MARK: - Trackpad input

    /// What one trackpad event means: a two-finger gesture is replayed as a
    /// finger swipe (down, moves, up), a classic wheel stays a wheel scroll.
    enum TrackpadGesture {
        case began
        case changed
        case ended
        case wheel
    }

    /// Swipe replay state: where the finger went down (video pixels), where
    /// it is now, and whether the down was actually sent yet (slop gate).
    struct SwipeState {
        let startUnit: CGPoint
        let startPixel: CGPoint
        var pixel: CGPoint
        var active = false
    }

    /// One trackpad event from the mirror window. `unitPoint` is the pointer
    /// position inside the video frame (0...1, top-left origin).
    ///
    /// A two-finger gesture is a real Android finger swipe: the launcher,
    /// lists and games get touch motion, not wheel ticks. Movement under a
    /// small slop sends nothing, so a two-finger tap does not become a
    /// stray touch. A classic mouse wheel keeps the wheel path.
    func handleTrackpadGesture(
        _ gesture: TrackpadGesture,
        deltaX: Double,
        deltaY: Double,
        inverted: Bool,
        precise: Bool,
        unitPoint: CGPoint
    ) {
        guard phase == .live, let engine else { return }

        if gesture == .wheel {
            let units = scrollMapper.units(
                deltaX: deltaX, deltaY: deltaY, inverted: inverted,
                precise: precise, momentum: false)
            guard units.h != 0 || units.v != 0 else { return }
            engine.sendScroll(h: units.h, v: units.v, atUnitPoint: unitPoint)
            return
        }

        guard let size = engine.videoPixelSize, size.width > 0, size.height > 0 else { return }
        // Physical finger motion: right and up are positive.
        let physicalX = inverted ? -deltaX : deltaX
        let physicalY = inverted ? -deltaY : deltaY
        let gain = MirrorScrollMapper.pixelsPerPoint

        switch gesture {
        case .began:
            let start = CGPoint(x: unitPoint.x * size.width, y: unitPoint.y * size.height)
            swipe = SwipeState(startUnit: unitPoint, startPixel: start, pixel: start)

        case .changed:
            // A missing begin (some devices skip `.began`) starts here.
            if swipe == nil {
                let start = CGPoint(x: unitPoint.x * size.width, y: unitPoint.y * size.height)
                swipe = SwipeState(startUnit: unitPoint, startPixel: start, pixel: start)
            }
            guard var state = swipe else { return }
            // Phone y grows downward: a finger moving up lowers y. X is
            // negated (verified on device) because the trackpad gesture and
            // the phone's x axis run opposite ways here.
            state.pixel.x -= physicalX * gain
            state.pixel.y -= physicalY * gain
            if !state.active {
                let moved = hypot(state.pixel.x - state.startPixel.x, state.pixel.y - state.startPixel.y)
                guard moved >= MirrorScrollMapper.swipeSlopPixels else {
                    swipe = state
                    return
                }
                state.active = true
                // The down goes at the gesture origin, then the first move
                // carries the distance already travelled.
                engine.sendTouch(.down, atUnitPoint: state.startUnit)
            }
            swipe = state
            engine.sendTouch(.move, atUnitPoint: clampedUnitPoint(for: state.pixel, in: size))

        case .ended:
            guard let state = swipe else { return }
            swipe = nil
            guard state.active else { return }
            engine.sendTouch(.up, atUnitPoint: clampedUnitPoint(for: state.pixel, in: size))

        case .wheel:
            break
        }
    }

    /// Video pixel point -> normalized video point, clamped inside the frame.
    func clampedUnitPoint(for pixel: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(
            x: min(max(pixel.x / size.width, 0), 1),
            y: min(max(pixel.y / size.height, 0), 1)
        )
    }

    // MARK: - Keyboard

    /// One Mac key event from the mirror window, as native scrcpy UHID
    /// (`-K`): maintain the held-key set and send a full HID report per
    /// change. Android sees a physical keyboard, so the soft IME stays
    /// hidden. Enter follows Mac chat semantics via the modifier byte
    /// (see `MirrorKeyboard.modifierByte(from:for:)`).
    func handleKey(
        isDown: Bool,
        macKeyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isRepeat: Bool
    ) {
        guard phase == .live, let engine else { return }
        // Modifiers arrive as flagsChanged on macOS; if one ever lands here
        // as keyDown, just refresh the report from flags.
        guard !MirrorKeyboard.isModifierKey(macKeyCode) else {
            sendHidReport(engine: engine, modifiers: modifiers, currentKey: nil)
            return
        }
        // ⌘V: native paste (upstream semantics) — set the phone clip from
        // the Mac pasteboard and let the server press KEYCODE_PASTE, so a
        // copy made <1 poll ago still lands. No HID Ctrl+V is sent.
        if isDown, !isRepeat, macKeyCode == 0x09, modifiers.contains(.command),
           !modifiers.contains(.shift), !modifiers.contains(.control),
           !modifiers.contains(.option) {
            if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                sendMacClipboard(text, paste: true)
                return
            }
            if let (data, mime) = Self.pasteboardImage(from: .general) {
                pasteImage(data, mimeType: mime)
                return
            }
        }
        guard let usage = MirrorKeyboard.hidUsage(
            for: macKeyCode, commandHeld: modifiers.contains(.command)) else { return }
        if isDown {
            pressedKeys.insert(macKeyCode)
            if isLocked() && isBlackFrame && !isRepeat {
                updateLockedTypedCount(macKeyCode: macKeyCode, usage: usage, modifiers: modifiers)
            }
        } else {
            pressedKeys.remove(macKeyCode)
        }
        syncCaps(engine: engine, modifiers: modifiers)
        sendHidReport(engine: engine, modifiers: modifiers, currentKey: macKeyCode)
    }

    /// Timestamp of the last wake keycode so rapid hover/focus does not spam.
    func pressBack(isDown: Bool) {
        guard phase == .live, let engine else { return }
        if isDown { PersistentLogStore.shared.log("mirror · system key back") }
        engine.sendKey(action: isDown ? 0 : 1, keycode: 4, repeatCount: 0, metaState: 0)
    }

    func pressHome(isDown: Bool) {
        guard phase == .live, let engine else { return }
        if isDown { PersistentLogStore.shared.log("mirror · system key home") }
        engine.sendKey(action: isDown ? 0 : 1, keycode: 3, repeatCount: 0, metaState: 0)
    }

    func pressRecents(isDown: Bool) {
        guard phase == .live, let engine else { return }
        if isDown { PersistentLogStore.shared.log("mirror · system key recents") }
        engine.sendKey(action: isDown ? 0 : 1, keycode: 187, repeatCount: 0, metaState: 0)
    }

    // MARK: - Media keys (Mac media keys -> phone, via inject-keycode)

    /// One down+up pair per press (held-key auto-repeat re-sends the pair,
    /// so holding a media key ramps). Brightness codes verified on device:
    /// 220 steps down, 221 steps up (Android KEYCODE_BRIGHTNESS_*).
    func pressVolumeUp() { pressMediaKey(24, label: "volume up") }
    func pressVolumeDown() { pressMediaKey(25, label: "volume down") }
    /// Mute cannot ride inject-keycode: mute toggling acts on the first
    /// down only, and the server's first down is dropped on this Android
    /// build (see sendKeyPress) — wire presses, long holds, UHID consumer
    /// reports and `cmd media_session dispatch mute` all verified no-op
    /// on device, while `input keyevent 164` toggles. Mirror already
    /// requires ADB, so shell out (same pattern as shade expand/collapse).
    func pressMute() {
        guard phase == .live else { return }
        PersistentLogStore.shared.log("mirror · volume mute")
        guard let serial = serial() else {
            if let engine { sendKeyPress(engine: engine, keycode: 164) }
            return
        }
        Task { [adb] in _ = try? await adb.shell(["input", "keyevent", "164"], serial: serial) }
    }
    func pressBrightnessUp() { pressMediaKey(221, label: "brightness up") }
    func pressBrightnessDown() { pressMediaKey(220, label: "brightness down") }

    /// Android toggles power on KEYCODE_POWER: awake -> sleep/lock,
    /// asleep -> wake to lockscreen. Mac Power/DND key lands here.
    func pressPowerToggle() { pressMediaKey(26, label: "power toggle") }

    /// ⌃⌘P press: power down held until releasePowerHold(). Android turns a
    /// short press into power toggle and a long hold into the power menu. A
    /// lone down is dropped on this build, so the repeat down is what
    /// actually starts the press.
    func pressPowerHold() {
        guard phase == .live, let engine else { return }
        PersistentLogStore.shared.log("mirror · power down")
        engine.sendKey(action: 0, keycode: 26, repeatCount: 0, metaState: 0)
        engine.sendKey(action: 0, keycode: 26, repeatCount: 1, metaState: 0)
    }

    func releasePowerHold() {
        guard phase == .live, let engine else { return }
        PersistentLogStore.shared.log("mirror · power up")
        engine.sendKey(action: 1, keycode: 26, repeatCount: 0, metaState: 0)
    }

    /// ⌃⌘S screenshot shortcut: saves the phone screen (PNG via
    /// `adb exec-out screencap -p`) to the configured folder (macOS screenshot
    /// folder by default). Never writes to the phone.
    func takeScreenshot() {
        guard phase == .live, let serial = serial() else { return }
        PersistentLogStore.shared.log("mirror · screenshot")
        let directory = screenshotDirectory()
        let reveal = screenshotReveal()
        Task { [adb] in
            do {
                let png = try await adb.screenshot(serial: serial)
                let url = try Self.writeScreenshot(png, directory: directory)
                PersistentLogStore.shared.log("mirror · screenshot saved \(url.path)")
                if reveal {
                    await MainActor.run {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            } catch {
                PersistentLogStore.shared.log(
                    "mirror · screenshot failed \(error.localizedDescription)")
            }
        }
    }
}
