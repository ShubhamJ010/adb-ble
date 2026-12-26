import AppKit
import CoreVideo
import Darwin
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
    /// Decoded video pixel size. Flips when the device rotates: the server
    /// sends a fresh encoder config with swapped dimensions. This is the
    /// panel's resize + input-mapping truth; `deviceSize` below is only the
    /// pre-first-frame fallback (`wm size` is physical, never rotates).
    private(set) var videoSize: CGSize?
    /// True while a rotation transition (blur + panel morph) is in flight.
    private(set) var isRotating = false
    /// True when decoded frames stay pure black for >=350ms (FLAG_SECURE / PIN).
    private(set) var isBlackFrame = false
    /// Masked character count typed while locked on a black PIN/password screen.
    private(set) var lockedTypedCount = 0
    /// True only while Mac `AVAudioEngine` is running and linked to Android's active mic demand.
    private(set) var isMicActive = false
    /// Normalized 0...1 Mac mic audio level for upper-edge glow beat reactivity.
    private(set) var micLevel: Double = 0

    /// Set by the window controller on open: start as soon as scrcpy is
    /// located, so opening the window is the only user gesture needed.
    var startWhenReady = false
    /// One automatic retry after a startup timeout (flaky first-frame
    /// stall, mostly on virtual-display starts); reset on live/stop.
    @ObservationIgnored private var startupRetryUsed = false
    /// Package requested for the next start; nil = full-display mirror.
    /// Snapshotted into `singleAppPackage` when the run starts, so a phone
    /// foreground change never retargets a running mirror.
    @ObservationIgnored var requestedSingleAppPackage: String?
    /// True when the active session forwards phone audio only (no video/control).
    private(set) var isAudioOnly = false
    /// Intent for the next deferred start once `scrcpy` finishes locating.
    @ObservationIgnored var requestedAudioOnly = false
    /// Package this run shows on a virtual display, nil for full mirror.
    private(set) var singleAppPackage: String?
    /// Sampled top-edge color of the active frame in single-app mode, used to
    /// bleed the app's header tint into the synthetic status bar strip.
    private(set) var topEdgeColor: MirrorTopEdgeColor?

    static let rotationDirtyKey = "mirror.forcedRotationPending"
    static let priorAutoRotateKey = "mirror.priorAutoRotate"

    @ObservationIgnored private let adb: AdbRunning
    @ObservationIgnored private let defaults: UserDefaults
    /// ADB serial (`ip:port`) while the transport is live, nil otherwise.
    @ObservationIgnored private let serial: () -> String?
    /// True when phone battery is low and unplugged, to drop FPS/bitrate.
    @ObservationIgnored private let lowPower: () -> Bool
    /// True when physical phone display should turn off while mirroring.
    @ObservationIgnored private let screenOff: () -> Bool
    /// True when the Mac microphone should feed the phone mic while mirroring.
    @ObservationIgnored private let micForwarding: () -> Bool
    /// True when closing a single-app mirror should close the app instead of
    /// returning it to the phone's main display.
    @ObservationIgnored private let closeAppOnExit: () -> Bool
    /// Folder for `⌃⌘S` screenshots; nil falls back to macOS screenshot folder.
    @ObservationIgnored private let screenshotDirectory: () -> URL
    /// True when a saved screenshot should be revealed in Finder.
    @ObservationIgnored private let screenshotReveal: () -> Bool
    /// True when Android Keyguard is currently locked.
    @ObservationIgnored private let isLocked: () -> Bool
    /// Native-clipboard phone -> Mac sink (AppModel applies + logs it).
    @ObservationIgnored private let phoneClipboard: (String) -> Void
    /// Echo guards: last text sent to / received from the phone this run.
    @ObservationIgnored private var mirrorClipSent = ""
    @ObservationIgnored private var mirrorClipReceived = ""
    @ObservationIgnored private var engine: ScrcpyStreamEngine?
    @ObservationIgnored private var locateTask: Task<Void, Never>?
    /// Device display size in pixels (`wm size`), fetched by the panel
    /// controller to aspect-fit the window.
    @ObservationIgnored private(set) var deviceSize: (width: Int, height: Int)?
    /// Size the panel aspect-fits to: live video size, else `wm size`.
    var displaySize: CGSize? {
        if let videoSize { return videoSize }
        guard let deviceSize else { return nil }
        return CGSize(width: deviceSize.width, height: deviceSize.height)
    }
    @ObservationIgnored private var runID = UUID()
    @ObservationIgnored private var hasLocated = false
    /// Decoded frames arrive at stream rate (up to 60/s); publishing every
    /// one invalidates SwiftUI + re-renders via CIContext each time.
    /// Coalesce to display rate — dropped frames are simply never shown,
    /// the next decoded frame replaces them. Same gate transfers use.
    @ObservationIgnored private let frameGate = TransferProgressGate(interval: 1.0 / 60.0)
    @ObservationIgnored private let topEdgeColorGate = TransferProgressGate(interval: 0.12)
    /// Raw-PCM sink for the audio socket; silent unless packets arrive.
    @ObservationIgnored private let audioPlayer = MirrorAudioPlayer()
    /// Trackpad scroll calibration (one place for gain/direction).
    @ObservationIgnored private let scrollMapper = MirrorScrollMapper()
    /// In-flight two-finger swipe replay (nil between gestures).
    @ObservationIgnored private var swipe: SwipeState?
    /// Mac keys currently held (HID slot keys only; modifiers ride flags).
    @ObservationIgnored private var pressedKeys: Set<UInt16> = []
    /// Caps Lock state last toggled on the phone UHID device.
    @ObservationIgnored private var capsSent = false
    @ObservationIgnored private var blackFrameWork: DispatchWorkItem?
    /// Black streak ADB-confirmed as NOT FLAG_SECURE (e.g. ChatGPT/X dark
    /// UI): stay suppressed until a cheap tier-1 scan sees content again.
    /// One-shot per streak — never polled.
    @ObservationIgnored private var blackSuppressed = false
    /// True between the 350ms timer firing and the ADB verdict landing, so
    /// sustained black frames cannot schedule duplicate confirms.
    @ObservationIgnored private var blackConfirmPending = false
    @ObservationIgnored private var blackConfirmTask: Task<Void, Never>?
    /// Bumped whenever a black streak ends, invalidating in-flight confirms.
    @ObservationIgnored private var blackStreak = UUID()
    /// Last dense streak-exit check; throttles tier-2 to ~2Hz while a
    /// streak is decided, so a wrong verdict self-heals within 0.5s.
    @ObservationIgnored private var lastStreakCheckAt: Date = .distantPast

    private func resetBlackDetection() {
        isBlackFrame = false
        blackSuppressed = false
        blackConfirmPending = false
        blackConfirmTask?.cancel()
        blackConfirmTask = nil
        blackStreak = UUID()
        lastStreakCheckAt = .distantPast
    }


    init(
        adb: AdbRunning,
        defaults: UserDefaults = .standard,
        serial: @escaping () -> String?,
        lowPower: @escaping () -> Bool = { false },
        screenOff: @escaping () -> Bool = { true },
        micForwarding: @escaping () -> Bool = { false },
        closeAppOnExit: @escaping () -> Bool = { true },
        screenshotDirectory: @escaping () -> URL = { MirrorSession.macScreenshotDirectory() },
        screenshotReveal: @escaping () -> Bool = { false },
        isLocked: @escaping () -> Bool = { false },
        phoneClipboard: @escaping (String) -> Void = { _ in }
    ) {
        self.adb = adb
        self.defaults = defaults
        self.serial = serial
        self.lowPower = lowPower
        self.screenOff = screenOff
        self.micForwarding = micForwarding
        self.closeAppOnExit = closeAppOnExit
        self.screenshotDirectory = screenshotDirectory
        self.screenshotReveal = screenshotReveal
        self.isLocked = isLocked
        self.phoneClipboard = phoneClipboard
    }

    var isMirroring: Bool {
        phase == .live || phase == .starting
    }

    func setRotating(_ rotating: Bool) {
        if isRotating != rotating { isRotating = rotating }
    }

    // MARK: - scrcpy

    /// Always-on pocket wedges sit idle on launch: reflect that without
    /// locating scrcpy or touching ADB until the user opens the wedge or
    /// picks an app.
    func markPocketIdle() {
        guard !isMirroring else { return }
        locateTask?.cancel()
        locateTask = nil
        startWhenReady = false
        phase = .idle
    }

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
                self.start(audioOnly: self.requestedAudioOnly)
            }
        }
    }

    // MARK: - Mirror lifecycle

    func start(audioOnly: Bool = false) {
        guard !isMirroring else { return }
        guard let serial = serial() else {
            phase = .failed("ADB is not connected. Connect the phone, then start the mirror.")
            return
        }
        guard let install else {
            requestedAudioOnly = audioOnly
            if locateTask == nil { prepareIfNeeded() }
            return
        }

        if hasPendingDeviceRestore {
            restorePendingDeviceState()
        }

        let run = UUID()
        runID = run
        isAudioOnly = audioOnly
        requestedAudioOnly = audioOnly
        singleAppPackage = audioOnly ? nil : requestedSingleAppPackage
        mirrorClipSent = ""
        mirrorClipReceived = ""
        latestFrame = nil
        topEdgeColor = nil
        videoSize = nil
        isRotating = false
        frameGate.reset()
        topEdgeColorGate.reset()
        phase = .starting

        let onAudio: (Data) -> Void = { [weak self] data in
            guard let self else { return }
            self.audioPlayer.enqueuePacket(data)
            if audioOnly {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.runID == run, self.phase == .starting else { return }
                    self.phase = .live
                    self.startupRetryUsed = false
                }
            }
        }
        let onAudioConfig: (Data) -> Void = { [weak self] data in
            self?.audioPlayer.configureAac(data)
        }
        // VoIP downlink arrives as raw PCM: bypass the scrcpy AAC decoder.
        let onVoipAudio: (Data) -> Void = { [weak self] data in
            self?.audioPlayer.enqueue(data)
        }
        let onClipboard: (String) -> Void = { [weak self] text in
            guard let self, self.runID == run else { return }
            self.applyPhoneClipboard(text)
        }
        let onExit: (String?) -> Void = { [weak self] error in
            guard let self, self.runID == run else { return }
            let wasStarting = self.phase == .starting
            PersistentLogStore.shared.log("mirror · engine exit \(error ?? "ok")")
            self.displayPowerWork?.cancel()
            self.displayPowerWork = nil
            self.blackFrameWork?.cancel()
            self.blackFrameWork = nil
            self.resetBlackDetection()
            self.lockedTypedCount = 0
            self.isMicActive = false
            self.micLevel = 0
            self.isRotating = false
            self.engine = nil
            self.isAudioOnly = false
            self.requestedAudioOnly = false
            self.singleAppPackage = nil
            self.topEdgeColor = nil
            self.audioPlayer.stop()
            self.latestFrame = nil
            self.phase = error.map { Phase.failed($0) } ?? .idle
            // First-frame stall (virtual-display starts especially) is
            // transient: one immediate retry usually goes live. User
            // close lands in stop() first (phase idle, runID bumped),
            // so it can never resurrect the mirror.
            if wasStarting, self.startWhenReady, !self.startupRetryUsed,
               error?.contains("timed out starting") == true {
                self.startupRetryUsed = true
                PersistentLogStore.shared.log("mirror · startup timed out, retrying once")
                self.start(audioOnly: audioOnly)
            }
        }
        let onVideoSize: (CGSize) -> Void = { [weak self] size in
            guard let self, self.runID == run, size.width > 0, size.height > 0 else { return }
            if size != self.videoSize { self.videoSize = size }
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
            let size = CGSize(
                width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
            if size != self.videoSize { self.videoSize = size }
            self.latestFrame = buffer
            self.updateTopEdgeColor(for: buffer)
            self.updateBlackFrameState(for: buffer, run: run)
            if self.phase == .starting { self.phase = .live; self.startupRetryUsed = false }
        }
        let onMicStateChange: (Bool) -> Void = { [weak self] active in
            DispatchQueue.main.async {
                guard let self, self.runID == run else { return }
                self.isMicActive = active
                if !active { self.micLevel = 0 }
            }
        }
        let onMicLevel: (Double) -> Void = { [weak self] level in
            DispatchQueue.main.async {
                guard let self, self.runID == run, self.isMicActive else { return }
                self.micLevel = level
            }
        }
        let engine = ScrcpyStreamEngine(adb: adb, defaults: defaults)
        self.engine = engine
        do {
            try engine.start(
                install: install, serial: serial, lowPower: lowPower(), screenOff: screenOff(),
                micForwarding: micForwarding(), singleAppPackage: singleAppPackage,
                destroyContentOnClose: closeAppOnExit(), audioOnly: audioOnly,
                onExit: onExit, onFrame: onFrame, onVideoSize: onVideoSize,
                onAudio: onAudio, onAudioConfig: onAudioConfig, onClipboard: onClipboard,
                onMicStateChange: onMicStateChange, onMicLevel: onMicLevel,
                onVoipAudio: onVoipAudio)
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
        clearRunState()
        forcedRotation = nil // in-memory toggle ends with stream; persisted flag heals on ADB reconnect
        phase = .failed("ADB is not connected. Connect the phone, then start the mirror.")
    }

    /// Tears down every per-run resource; shared by stop and ADB disconnect.
    private func clearRunState() {
        displayPowerWork?.cancel()
        displayPowerWork = nil
        blackFrameWork?.cancel()
        blackFrameWork = nil
        resetBlackDetection()
        lockedTypedCount = 0
        isMicActive = false
        micLevel = 0
        isRotating = false
        swipe = nil
        pressedKeys.removeAll()
        capsSent = false
        frameGate.reset()
        topEdgeColorGate.reset()
        audioPlayer.stop()
        latestFrame = nil
        topEdgeColor = nil
        engine?.stop()
        engine = nil
        isAudioOnly = false
        requestedAudioOnly = false
        singleAppPackage = nil
        requestedSingleAppPackage = nil
    }

    /// Locked user rotation from a manual rotate (`cmd window`), or nil.
    /// Persisted in `UserDefaults` (`rotationDirtyKey`) so an ADB drop,
    /// crash, or quick app quit still clears `set-ignore-orientation-request`
    /// and `user-rotation lock` on the next connect or start.
    @ObservationIgnored private var forcedRotation: Int?
    @ObservationIgnored private var rotationGeneration = 0

    var hasPendingDeviceRestore: Bool {
        forcedRotation != nil
            || defaults.bool(forKey: Self.rotationDirtyKey)
            || defaults.string(forKey: ScrcpyStreamEngine.imeRestoreKey) != nil
    }

    /// Toggle the device into the other orientation via locked user
    /// rotation with orientation requests ignored, so even
    /// portrait-locked apps (YouTube feed/watch) rotate. Tradeoff,
    /// device-verified: while forced, portrait-locked launcher strands
    /// its portrait layout in the landscape frame — toggle back or
    /// stop the mirror (stop frees both) to restore. The encoder flip
    /// drives the panel resize.
    /// Target flips from our own last lock, not videoSize: in a
    /// portrait-locked app videoSize never changes, so deriving from it
    /// re-sent landscape on every press and never toggled back.
    func rotateDevice() {
        guard phase == .live, let serial = serial() else { return }
        guard singleAppPackage == nil else {
            PersistentLogStore.shared.log("mirror · rotate ignored in single-app mode")
            return
        }
        let target = forcedRotation.map { $0 == 1 ? 0 : 1 }
            ?? ((videoSize.map { $0.width > $0.height } ?? false) ? 0 : 1)
        PersistentLogStore.shared.log("mirror · force rotate -> \(target == 1 ? "landscape" : "portrait")")
        rotationGeneration &+= 1
        defaults.set(true, forKey: Self.rotationDirtyKey)
        forcedRotation = target
        let adb = self.adb
        let defaults = self.defaults
        Task {
            if defaults.object(forKey: Self.priorAutoRotateKey) == nil,
               let raw = try? await adb.shell(["settings get system accelerometer_rotation"], serial: serial) {
                let val = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if val == "0" || val == "1" {
                    await MainActor.run {
                        if defaults.object(forKey: Self.priorAutoRotateKey) == nil {
                            defaults.set(val, forKey: Self.priorAutoRotateKey)
                        }
                    }
                }
            }
            _ = try? await adb.shell(
                ["cmd window set-ignore-orientation-request true; cmd window user-rotation lock \(target)"],
                serial: serial)
        }
    }

    /// Clears `set-ignore-orientation-request`, `user-rotation lock`, and
    /// any stranded `show_ime_with_hard_keyboard` override on the phone.
    /// Keeps persisted dirty flags until `adb.shell` actually succeeds so
    /// an ADB drop or mid-quit termination self-heals on the next connect.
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
    private func applyPhoneClipboard(_ text: String) {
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
        // ⌘V: native paste (upstream semantics) — set the phone clip from
        // the Mac pasteboard and let the server press KEYCODE_PASTE, so a
        // copy made <1 poll ago still lands. No HID Ctrl+V is sent.
        if isDown, !isRepeat, macKeyCode == 0x09, modifiers.contains(.command),
           !modifiers.contains(.shift), !modifiers.contains(.control),
           !modifiers.contains(.option),
           let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
            sendMacClipboard(text, paste: true)
            return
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
    private var lastWakeAt: Date = .distantPast
    /// Timestamp of the last display-off re-assertion to avoid spamming control socket.
    @ObservationIgnored private var lastDisplayOffAt: Date = .distantPast
    @ObservationIgnored private var displayPowerWork: DispatchWorkItem?
    /// Android system Back/Home via inject-keycode (Esc / ⌥W in window).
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

    /// Reads macOS's live screenshot location (`com.apple.screencapture`),
    /// expanding `~` and falling back to ~/Desktop if unset or missing.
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

    private func pressMediaKey(_ keycode: Int, label: String) {
        guard phase == .live, let engine else { return }
        PersistentLogStore.shared.log("mirror · \(label)")
        sendKeyPress(engine: engine, keycode: keycode)
    }

    /// Down + synthetic repeat + up. The server stamps the first down with
    /// eventTime == downTime, which this Android build drops for
    /// volume/power keys (verified on device: lone down/up pairs never
    /// adjust volume; the repeat down counts exactly once per press).
    private func sendKeyPress(engine: ScrcpyStreamEngine, keycode: Int) {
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

    private func applyDisplayPower(on: Bool) {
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
    private func syncCaps(engine: ScrcpyStreamEngine, modifiers: NSEvent.ModifierFlags) {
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

    private func sendHidReport(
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

    private func updateLockedTypedCount(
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

    private func updateBlackFrameState(for buffer: CVPixelBuffer, run: UUID) {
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

    static func hasVisibleContent(_ buffer: CVPixelBuffer, dense: Bool) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let width: Int
        let height: Int
        let isContent: (Int, Int) -> Bool
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return true }
            width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            // Black is Y=16 (video range) / 0 (full range); the margin
            // absorbs encoder ringing around flat black.
            let threshold: UInt8 = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 24 : 10
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            isContent = { x, y in ptr[y * stride + x] > threshold }
        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return true }
            width = CVPixelBufferGetWidth(buffer)
            height = CVPixelBufferGetHeight(buffer)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            isContent = { x, y in
                let offset = y * stride + x * 4
                return ptr[offset] > 16 || ptr[offset + 1] > 16 || ptr[offset + 2] > 16
            }
        default:
            // Unknown format: never claim black (matches the old guard).
            return true
        }
        guard width >= 8, height >= 8 else { return true }
        for rowFraction in [0.08, 0.15, 0.30, 0.50, 0.70, 0.85, 0.93] {
            let y = min(height - 1, Int(rowFraction * Double(height)))
            for colFraction in [0.12, 0.35, 0.50, 0.65, 0.88] {
                let x = min(width - 1, Int(colFraction * Double(width)))
                if isContent(x, y) { return true }
            }
        }
        if !dense { return false }
        // Exclude status bar (top ~6%) and gesture bar (bottom ~4%):
        // system bars stay rendered over FLAG_SECURE black, so scanning
        // them would mask every secure/PIN screen.
        var y = max(3, height / 16)
        let yMax = height * 24 / 25
        while y < yMax {
            var x = 3
            while x < width {
                if isContent(x, y) { return true }
                x += 6
            }
            y += 6
        }
        return false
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

    /// Android long-press (two-finger hold on the trackpad): one finger
    /// down, held past Android's ~500ms long-press timeout, then up. No
    /// move events, so the target must stay still — same result as holding
    /// a finger on the phone (context menus, "hold to edit", drag pickup).
    func handleLongPress(atUnitPoint point: CGPoint) {
        guard phase == .live, let engine else { return }
        engine.sendTouch(.down, atUnitPoint: point)
        Task { [weak engine] in
            try? await Task.sleep(for: .milliseconds(650))
            engine?.sendTouch(.up, atUnitPoint: point)
        }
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

    private func updateTopEdgeColor(for buffer: CVPixelBuffer) {
        guard singleAppPackage != nil else { return }
        guard topEdgeColor == nil || topEdgeColorGate.admits() else { return }
        guard let sampled = Self.sampleTopEdgeColor(buffer) else { return }
        if let current = topEdgeColor, !current.differsSignificantly(from: sampled) {
            return
        }
        topEdgeColor = sampled
    }

    /// Samples a row near the very top edge of the decoded frame (12 points across
    /// the middle 84% of width) so the synthetic single-app status bar bleeds the
    /// app's own top-bar background color.
    static func sampleTopEdgeColor(_ buffer: CVPixelBuffer) -> MirrorTopEdgeColor? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let sampleCount = 12
        var rSum = 0.0
        var gSum = 0.0
        var bSum = 0.0

        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
            let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            let uvWidth = CVPixelBufferGetWidthOfPlane(buffer, 1)
            let uvHeight = CVPixelBufferGetHeightOfPlane(buffer, 1)
            guard width >= 16, height >= 8, uvWidth >= 8, uvHeight >= 4 else { return nil }
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            let uvPtr = uvBase.assumingMemoryBound(to: UInt8.self)
            let fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let yRow = min(3, height - 1)
            let uvRow = min(yRow / 2, uvHeight - 1)

            for idx in 0..<sampleCount {
                let frac = 0.08 + 0.84 * (Double(idx) / Double(sampleCount - 1))
                let x = min(width - 1, Int(frac * Double(width)))
                let uvX = min(uvWidth - 1, x / 2)
                let yRaw = Double(yPtr[yRow * yStride + x])
                let uvOffset = uvRow * uvStride + uvX * 2
                let cbRaw = Double(uvPtr[uvOffset])
                let crRaw = Double(uvPtr[uvOffset + 1])

                let yVal = fullRange ? yRaw / 255.0 : max(0, (yRaw - 16.0) / 219.0)
                let cbVal = (cbRaw - 128.0) / (fullRange ? 255.0 : 224.0)
                let crVal = (crRaw - 128.0) / (fullRange ? 255.0 : 224.0)

                rSum += min(max(yVal + 1.5748 * crVal, 0), 1)
                gSum += min(max(yVal - 0.1873 * cbVal - 0.4681 * crVal, 0), 1)
                bSum += min(max(yVal + 1.8556 * cbVal, 0), 1)
            }
        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
            let width = CVPixelBufferGetWidth(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            guard width >= 16, height >= 8 else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            let row = min(3, height - 1)

            for idx in 0..<sampleCount {
                let frac = 0.08 + 0.84 * (Double(idx) / Double(sampleCount - 1))
                let x = min(width - 1, Int(frac * Double(width)))
                let offset = row * stride + x * 4
                bSum += Double(ptr[offset]) / 255.0
                gSum += Double(ptr[offset + 1]) / 255.0
                rSum += Double(ptr[offset + 2]) / 255.0
            }
        default:
            return nil
        }

        let count = Double(sampleCount)
        return MirrorTopEdgeColor(red: rSum / count, green: gSum / count, blue: bSum / count)
    }
}

struct MirrorTopEdgeColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    var luminance: Double {
        0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    func differsSignificantly(from other: MirrorTopEdgeColor) -> Bool {
        let dr = abs(red - other.red)
        let dg = abs(green - other.green)
        let db = abs(blue - other.blue)
        return max(dr, max(dg, db)) > 0.015
    }
}
