import AppKit
import CoreVideo
import Darwin
import Foundation

extension MirrorSession {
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

    var displaySize: CGSize? {
        if let videoSize { return videoSize }
        guard let deviceSize else { return nil }
        return CGSize(width: deviceSize.width, height: deviceSize.height)
    }
    func resetBlackDetection() {
        isBlackFrame = false
        blackSuppressed = false
        blackConfirmPending = false
        blackConfirmTask?.cancel()
        blackConfirmTask = nil
        blackStreak = UUID()
        lastStreakCheckAt = .distantPast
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


    private struct MirrorEngineCallbacks {
        let onAudio: (Data) -> Void
        let onAudioConfig: (Data) -> Void
        let onVoipAudio: (Data) -> Void
        let onClipboard: (String) -> Void
        let onExit: (String?) -> Void
        let onVideoSize: (CGSize) -> Void
        let onFrame: (CVPixelBuffer) -> Void
        let onMicStateChange: (Bool) -> Void
        let onMicLevel: (Double) -> Void
    }

    private func makeEngineCallbacks(
        run: UUID, audioOnly: Bool, serial: String
    ) -> MirrorEngineCallbacks {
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
            self?.handleEngineExit(error, run: run, audioOnly: audioOnly)
        }
        let onVideoSize: (CGSize) -> Void = { [weak self] size in
            guard let self, self.runID == run, size.width > 0, size.height > 0 else { return }
            if size != self.videoSize { self.videoSize = size }
        }
        let onFrame: (CVPixelBuffer) -> Void = { [weak self] buffer in
            self?.handleEngineFrame(buffer, run: run, serial: serial)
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
        return MirrorEngineCallbacks(
            onAudio: onAudio, onAudioConfig: onAudioConfig, onVoipAudio: onVoipAudio,
            onClipboard: onClipboard, onExit: onExit, onVideoSize: onVideoSize,
            onFrame: onFrame, onMicStateChange: onMicStateChange, onMicLevel: onMicLevel
        )
    }

    private func handleEngineExit(_ error: String?, run: UUID, audioOnly: Bool) {
        guard self.runID == run else { return }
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

    private func handleEngineFrame(_ buffer: CVPixelBuffer, run: UUID, serial: String) {
        guard self.runID == run else { return }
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

        let callbacks = makeEngineCallbacks(run: run, audioOnly: audioOnly, serial: serial)
        let engine = ScrcpyStreamEngine(adb: adb, defaults: defaults)
        self.engine = engine
        do {
            try engine.start(
                install: install, serial: serial, lowPower: lowPower(), screenOff: screenOff(),
                micForwarding: micForwarding(), singleAppPackage: singleAppPackage,
                destroyContentOnClose: closeAppOnExit(), audioOnly: audioOnly,
                onExit: callbacks.onExit, onFrame: callbacks.onFrame, onVideoSize: callbacks.onVideoSize,
                onAudio: callbacks.onAudio, onAudioConfig: callbacks.onAudioConfig, onClipboard: callbacks.onClipboard,
                onMicStateChange: callbacks.onMicStateChange, onMicLevel: callbacks.onMicLevel,
                onVoipAudio: callbacks.onVoipAudio)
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
    func clearRunState() {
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
}
