import AppKit
import CoreVideo
import Foundation

/// Mirror window state. Main thread only, like `AppModel`: the menu bar button,
/// the window and the engine callbacks all touch it there.
///
/// The session owns one scrcpy stream engine and nothing else. It never retries
/// on its own — a failed mirror shows the reason and waits for the user —
/// because a mirror is a visible window, not a background service.
@Observable
final class MirrorSession {
    enum Phase: Equatable {
        case checking
        case needsScrcpy
        case idle
        case starting
        case live
        case failed(String)

        var statusLabel: String {
            switch self {
            case .checking: return "Checking scrcpy…"
            case .needsScrcpy: return "scrcpy is missing"
            case .idle: return "Ready to mirror"
            case .starting: return "Starting…"
            case .live: return "Mirroring"
            case .failed: return "Stopped"
            }
        }
    }

    private(set) var phase: Phase = .checking
    private(set) var install: ScrcpyInstall?
    /// Latest decoded picture from the stream engine.
    private(set) var latestFrame: CVPixelBuffer?

    /// Set by the window controller on open: start as soon as scrcpy is
    /// located, so opening the window is the only user gesture needed.
    var startWhenReady = false

    @ObservationIgnored private let adb: AdbRunning
    /// ADB serial (`ip:port`) while the transport is live, nil otherwise.
    @ObservationIgnored private let serial: () -> String?
    @ObservationIgnored private var engine: ScrcpyStreamEngine?
    @ObservationIgnored private var locateTask: Task<Void, Never>?
    /// Device display size in pixels (`wm size`), fetched by the panel
    /// controller to aspect-fit the window.
    @ObservationIgnored private(set) var deviceSize: (width: Int, height: Int)?
    @ObservationIgnored private var runID = UUID()
    @ObservationIgnored private var hasLocated = false
    /// Decoded frames arrive at stream rate (up to 60/s); publishing every
    /// one invalidates SwiftUI + re-renders via CIContext each time.
    /// Coalesce to display rate — dropped frames are simply never shown,
    /// the next decoded frame replaces them. Same gate transfers use.
    @ObservationIgnored private let frameGate = TransferProgressGate(interval: 1.0 / 60.0)
    /// Raw-PCM sink for the audio socket; silent unless packets arrive.
    @ObservationIgnored private let audioPlayer = MirrorAudioPlayer()
    /// Trackpad scroll calibration (one place for gain/direction).
    @ObservationIgnored private let scrollMapper = MirrorScrollMapper()
    /// In-flight two-finger swipe replay (nil between gestures).
    @ObservationIgnored private var swipe: SwipeState?
    /// In-flight pinch replay (nil between gestures).
    @ObservationIgnored private var pinch: PinchState?
    /// Mac keys currently held (HID slot keys only; modifiers ride flags).
    @ObservationIgnored private var pressedKeys: Set<UInt16> = []
    /// Caps Lock state last toggled on the phone UHID device.
    @ObservationIgnored private var capsSent = false


    init(
        adb: AdbRunning,
        serial: @escaping () -> String?
    ) {
        self.adb = adb
        self.serial = serial
    }

    var isMirroring: Bool {
        phase == .live || phase == .starting
    }

    // MARK: - scrcpy

    /// Locates scrcpy the first time the window opens. Recheck stays explicit.
    func prepareIfNeeded() {
        guard !hasLocated else { return }
        refreshInstall()
    }

    func refreshInstall() {
        locateTask?.cancel()
        phase = .checking
        locateTask = Task { @MainActor [weak self] in
            let found = await ScrcpyLocator.locate()
            guard let self, !Task.isCancelled else { return }
            self.hasLocated = true
            self.install = found
            self.phase = found == nil ? .needsScrcpy : .idle
            self.locateTask = nil
            if self.startWhenReady, self.phase == .idle {
                self.start()
            }
        }
    }

    // MARK: - Mirror lifecycle

    func start() {
        guard !isMirroring else { return }
        guard let serial = serial() else {
            phase = .failed("ADB is not connected. Connect the phone, then start the mirror.")
            return
        }
        guard let install else {
            phase = .needsScrcpy
            return
        }

        let run = UUID()
        runID = run
        latestFrame = nil
        frameGate.reset()
        phase = .starting

        let onAudio: (Data) -> Void = { [weak self] data in
            self?.audioPlayer.enqueue(data)
        }
        let onExit: (String?) -> Void = { [weak self] error in
            guard let self, self.runID == run else { return }
            self.engine = nil
            self.audioPlayer.stop()
            self.latestFrame = nil
            self.phase = error.map { Phase.failed($0) } ?? .idle
        }
        let onFrame: (CVPixelBuffer) -> Void = { [weak self] buffer in
            guard let self, self.runID == run else { return }
            // ADB gate is continuous, not start-only: a dropped (or
            // re-ported) transport kills the run here on the main thread
            // instead of leaving the window showing a frozen last frame.
            guard self.serial() == serial else {
                self.handleAdbDisconnect()
                return
            }
            guard self.phase == .starting || self.frameGate.admits() else { return }
            self.latestFrame = buffer
            if self.phase == .starting { self.phase = .live }
        }
        let engine = ScrcpyStreamEngine(adb: adb)
        self.engine = engine
        do {
            try engine.start(
                install: install, serial: serial,
                onExit: onExit, onFrame: onFrame, onAudio: onAudio)
        } catch {
            self.engine = nil
            phase = .failed(error.localizedDescription)
        }
    }

    /// User stop, window close and app quit all land here: kill the engine
    /// now (no grace period to wait out) and cancel any pending locate, so
    /// a closed window cannot spring back to life when scrcpy is found.
    /// Transport dropped mid-run (AppModel tracking reports it; the app
    /// delegate forwards it while the window is open). Tears down now
    /// with the reason shown — no silent freeze, no auto-retry.
    func handleAdbDisconnect() {
        guard isMirroring else { return }
        runID = UUID()
        swipe = nil
        pinch = nil
        pressedKeys.removeAll()
        capsSent = false
        frameGate.reset()
        audioPlayer.stop()
        latestFrame = nil
        engine?.stop()
        engine = nil
        phase = .failed("ADB is not connected. Connect the phone, then start the mirror.")
    }

    func stop() {
        startWhenReady = false
        runID = UUID()
        swipe = nil
        pinch = nil
        pressedKeys.removeAll()
        capsSent = false
        frameGate.reset()
        audioPlayer.stop()
        locateTask?.cancel()
        locateTask = nil
        engine?.stop()
        engine = nil
        latestFrame = nil
        if phase != .needsScrcpy && phase != .checking {
            phase = .idle
        }
    }

    func restart() {
        stop()
        start()
    }

    // MARK: - Trackpad input

    /// What one trackpad event means: a two-finger gesture is replayed as a
    /// finger swipe (down, moves, up), a classic wheel stays a wheel scroll.
    enum TrackpadGesture {
        case began
        case changed
        case ended
        case wheel
        case magnifyBegan
        case magnifyChanged
        case magnifyEnded
    }

    /// In-flight pinch: where the two phone fingers live (video pixels) and
    /// how far the trackpad pinch has scaled them.
    private struct PinchState {
        let center: CGPoint
        var scale: Double
    }

    /// Swipe replay state: where the finger went down (video pixels), where
    /// it is now, and whether the down was actually sent yet (slop gate).
    private struct SwipeState {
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
        magnification: Double = 0,
        unitPoint: CGPoint
    ) {
        guard phase == .live, let engine else { return }

        switch gesture {
        case .magnifyBegan, .magnifyChanged, .magnifyEnded:
            PersistentLogStore.shared.log("mirror · magnify gesture=\(gesture)")
            handlePinch(gesture, magnification: magnification, unitPoint: unitPoint, engine: engine)
            return
        default:
            break
        }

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

        case .wheel, .magnifyBegan, .magnifyChanged, .magnifyEnded:
            break
        }
    }

    /// Trackpad pinch -> two Android fingers moving apart or together around
    /// the pointer. Both fingers stay down for the whole gesture, so apps see
    /// a true pinch (map zoom, photo zoom) instead of two taps.
    ///
    /// TODO(pinch): NOT WORKING on device. The `.magnify` event reaches the
    /// app (`mirror · pinch began`), but no zoom happens on the phone. The
    /// multi-pointer touch sequence (down, down, moves, up, up) needs to be
    /// checked against what the scrcpy server expects for a second pointer —
    /// probably the pointer-down ordering or the pointer slot index. Keep the
    /// diagnostics until this is fixed.
    private func handlePinch(
        _ gesture: TrackpadGesture,
        magnification: Double,
        unitPoint: CGPoint,
        engine: ScrcpyStreamEngine
    ) {
        let diagSize = engine.videoPixelSize
        PersistentLogStore.shared.log("mirror · pinch diag gesture=\(gesture) phase=\(phase) size=\(diagSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "nil")")
        guard let size = engine.videoPixelSize, size.width > 0, size.height > 0 else { return }
        let firstId = ScrcpyControlMessage.genericFingerPointerId
        let secondId = ScrcpyControlMessage.secondFingerPointerId
        let baseHalf = MirrorScrollMapper.pinchBaseHalfPixels

        switch gesture {
        case .magnifyBegan:
            PersistentLogStore.shared.log("mirror · pinch sent \(Int(size.width))x\(Int(size.height))")
            let center = CGPoint(x: unitPoint.x * size.width, y: unitPoint.y * size.height)
            pinch = PinchState(center: center, scale: 1)
            let half = clampedHalf(baseHalf, center: center, size: size)
            engine.sendTouch(.down, pointerId: firstId, atUnitPoint: clampedUnitPoint(for: CGPoint(x: center.x - half, y: center.y), in: size))
            engine.sendTouch(.down, pointerId: secondId, atUnitPoint: clampedUnitPoint(for: CGPoint(x: center.x + half, y: center.y), in: size))

        case .magnifyChanged:
            guard var state = pinch else { return }
            state.scale = min(max(state.scale * (1 + magnification), MirrorScrollMapper.pinchMinScale), MirrorScrollMapper.pinchMaxScale)
            pinch = state
            let half = clampedHalf(baseHalf * state.scale, center: state.center, size: size)
            engine.sendTouch(.move, pointerId: firstId, atUnitPoint: clampedUnitPoint(for: CGPoint(x: state.center.x - half, y: state.center.y), in: size))
            engine.sendTouch(.move, pointerId: secondId, atUnitPoint: clampedUnitPoint(for: CGPoint(x: state.center.x + half, y: state.center.y), in: size))

        case .magnifyEnded:
            guard let state = pinch else { return }
            pinch = nil
            let half = clampedHalf(baseHalf * state.scale, center: state.center, size: size)
            engine.sendTouch(.up, pointerId: firstId, atUnitPoint: clampedUnitPoint(for: CGPoint(x: state.center.x - half, y: state.center.y), in: size))
            engine.sendTouch(.up, pointerId: secondId, atUnitPoint: clampedUnitPoint(for: CGPoint(x: state.center.x + half, y: state.center.y), in: size))

        default:
            break
        }
    }

    /// Keep both pinch fingers inside the video: the half-distance never
    /// exceeds the room left and right of the pinch center.
    private func clampedHalf(_ half: Double, center: CGPoint, size: CGSize) -> Double {
        let room = min(Double(center.x), Double(size.width - center.x))
        return max(8, min(half, room))
    }

    /// Video pixel point -> normalized video point, clamped inside the frame.
    private func clampedUnitPoint(for pixel: CGPoint, in size: CGSize) -> CGPoint {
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
        guard MirrorKeyboard.hidUsage(
            for: macKeyCode, commandHeld: modifiers.contains(.command)) != nil else { return }
        if isDown {
            pressedKeys.insert(macKeyCode)
        } else {
            pressedKeys.remove(macKeyCode)
        }
        syncCaps(engine: engine, modifiers: modifiers)
        sendHidReport(engine: engine, modifiers: modifiers, currentKey: macKeyCode)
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
    private func syncCaps(engine: ScrcpyStreamEngine, modifiers: NSEvent.ModifierFlags) {
        let capsOn = modifiers.contains(.capsLock)
        guard capsOn != capsSent else { return }
        capsSent = capsOn
        engine.sendHidReport(MirrorKeyboard.hidReport(modifierByte: 0, usages: [57]))
    }

    private func sendHidReport(
        engine: ScrcpyStreamEngine,
        modifiers: NSEvent.ModifierFlags,
        currentKey: UInt16?
    ) {
        let byte: UInt8 = if let currentKey {
            MirrorKeyboard.modifierByte(from: modifiers, for: currentKey)
        } else {
            MirrorKeyboard.modifierByte(from: modifiers)
        }
        let commandHeld = modifiers.contains(.command)
        let usages = pressedKeys
            .compactMap { MirrorKeyboard.hidUsage(for: $0, commandHeld: commandHeld) }
            .sorted()
        engine.sendHidReport(MirrorKeyboard.hidReport(modifierByte: byte, usages: usages))
    }

    /// Drag (click, hold, move, release): one finger stays down for the
    /// whole gesture, so Android sees a swipe/drag, not a series of taps.
    func handleDragBegan(atUnitPoint point: CGPoint) {
        guard phase == .live, let engine else { return }
        engine.sendTouch(.down, atUnitPoint: point)
    }

    func handleDragMoved(atUnitPoint point: CGPoint) {
        guard phase == .live, let engine else { return }
        engine.sendTouch(.move, atUnitPoint: point)
    }

    func handleDragEnded(atUnitPoint point: CGPoint) {
        guard phase == .live, let engine else { return }
        engine.sendTouch(.up, atUnitPoint: point)
    }

    func refreshDeviceSize() async {
        guard let serial = serial(),
              let output = try? await adb.shell(["wm", "size"], serial: serial)
        else { return }
        var physical: (width: Int, height: Int)?
        var override: (width: Int, height: Int)?
        for line in output.components(separatedBy: .newlines) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let label = line[..<colon]
            let size = line[line.index(after: colon)...]
                .split(separator: "x")
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard size.count == 2 else { continue }
            if label.contains("Override") {
                override = (size[0], size[1])
            } else if label.contains("Physical") {
                physical = (size[0], size[1])
            }
        }
        deviceSize = override ?? physical
    }
}
