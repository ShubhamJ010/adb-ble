import CoreMedia
import CoreVideo
import Foundation
import Network
import VideoToolbox

extension ScrcpyStreamEngine {
    func stop() {
        finish(message: nil)
    }

    // MARK: - Lifecycle

    func isCurrent(_ run: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation == run
    }

    /// `run == nil` is the unconditional user stop; a numbered run only
    /// finishes itself, so a stale socket cannot kill a newer mirror.
    func finish(run: Int? = nil, message: String?) {
        if let run, !isCurrent(run) { return }
        stateLock.lock()
        generation &+= 1
        let listener = self.listener
        let connections = self.connections
        let control = self.controlConnection
        let waiters = self.controlWaiters
        self.controlWaiters.removeAll()
        let micListener = self.micListener
        let micConnection = self.micConnection
        let voipListener = self.voipListener
        let voipConnection = self.voipConnection
        let micCapture = self.micCapture
        let micStateHandler = self.onMicStateChange
        let needsWakeFallback = self.didTurnDisplayOff && control == nil && message != nil
        self.didTurnDisplayOff = false
        self.listener = nil
        self.connections = []
        self.controlConnection = nil
        self.micListener = nil
        self.micConnection = nil
        self.voipListener = nil
        self.voipConnection = nil
        self.onVoipAudio = nil
        self.micCapture = nil
        self.micPendingSends = 0
        self.onMicStateChange = nil
        self.onMicLevel = nil
        self.videoSize = nil
        let wasSingleApp = self.singleAppPackage != nil
        let wasUhidAttached = self.uhidAttached
        self.uhidAttached = false
        self.singleAppPackage = nil
        self.destroyContentOnClose = true
        stateLock.unlock()
        waiters.forEach { $0.resume() }
        if micCapture != nil {
            micStateHandler?(false)
        }
        let nonControl = connections.filter { $0.connection !== control }
        queue.async { [weak self] in
            listener?.cancel()
            nonControl.forEach { $0.connection.cancel() }
            micListener?.cancel()
            micConnection?.cancel()
            voipListener?.cancel()
            voipConnection?.cancel()
            self?.voipBuffer = Data()
            micCapture?.stop()
            self?.watchdogItem?.cancel()
            self?.watchdogItem = nil
        }
        if let control {
            let cancelTimeout = DispatchWorkItem { control.cancel() }
            queue.asyncAfter(deadline: .now() + 0.15, execute: cancelTimeout)
            if !wasSingleApp {
                control.send(
                    content: ScrcpyControlMessage.setDisplayPower(on: true),
                    completion: .contentProcessed { _ in })
            }
            if wasUhidAttached {
                control.send(
                    content: ScrcpyControlMessage.uhidDestroy(),
                    completion: .contentProcessed { _ in
                        cancelTimeout.cancel()
                        control.cancel()
                    })
            } else {
                cancelTimeout.cancel()
                control.cancel()
            }
        }
        teardownDecoder()
        reportExit(message)
        cleanUpRemote(wakeFallback: needsWakeFallback && !wasSingleApp)
    }

    func reportExit(_ message: String?) {
        stateLock.lock()
        if exitReported {
            stateLock.unlock()
            return
        }
        exitReported = true
        let handler = onExit
        stateLock.unlock()
        DispatchQueue.main.async { handler?(message) }
    }

    /// Skip the jar push when the phone already holds this exact jar
    /// (size match). Any probe failure falls back to pushing.
    static func remoteJarIsCurrent(
        jar: String, adb: AdbRunning, serial: String
    ) async -> Bool {
        guard let size = (try? FileManager.default
            .attributesOfItem(atPath: jar)[.size] as? NSNumber)?.int64Value
        else { return false }
        guard let output = try? await adb.shell(
            ["stat -c %s \(remoteJar)"], serial: serial),
              let remoteSize = Int64(output.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return false }
        return remoteSize == size
    }

    // MARK: - Stall watchdog

    func armWatchdog(run: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.sawPacket = false
            self.lastPacketAt = ProcessInfo.processInfo.systemUptime
            self.scheduleWatchdog(run: run)
        }
    }

    static func shouldFailStartup(sawPacket: Bool, idleSeconds: TimeInterval) -> Bool {
        !sawPacket && idleSeconds >= startupTimeout
    }

    /// Queue-confined. One 1s tick re-arms itself until the first packet,
    /// then stops for good — no polling of the phone, just a local deadline.
    func scheduleWatchdog(run: Int) {
        watchdogItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isCurrent(run) else { return }
            if self.sawPacket { return }
            let idle = ProcessInfo.processInfo.systemUptime - self.lastPacketAt
            if Self.shouldFailStartup(sawPacket: self.sawPacket, idleSeconds: idle) {
                self.finish(run: run, message: "Mirror stream failed: timed out starting")
            } else {
                self.scheduleWatchdog(run: run)
            }
        }
        watchdogItem = item
        queue.asyncAfter(deadline: .now() + 1, execute: item)
    }

    func touchPacket() {
        lastPacketAt = ProcessInfo.processInfo.systemUptime
        sawPacket = true
    }

    func cleanUpRemote(wakeFallback: Bool = false) {
        guard !serial.isEmpty else { return }
        let adb = self.adb
        let serial = self.serial
        let abstractName = String(format: "scrcpy_%08x", scid)
        let micAbstract = String(format: "adbble_mic_%08x", scid)
        let voipAbstract = String(format: "adbble_voip_%08x", scid)
        // Scope the kill to this run's scid: a bare pattern would kill an
        // unrelated scrcpy the user runs themselves.
        let scidHex = String(format: "%08x", scid)
        stateLock.lock()
        let shouldRestoreIme = changedImeSetting
        changedImeSetting = false
        let shouldCleanupMic = micForwardingEnabled
        micForwardingEnabled = false
        let shouldCleanupVoip = voipForwardingEnabled
        voipForwardingEnabled = false
        stateLock.unlock()
        let defaults = self.defaults
        let task = Task {
            if wakeFallback {
                _ = try? await adb.shell(["input keyevent 224"], serial: serial)
            }
            if shouldRestoreIme {
                await Self.restorePendingIme(adb: adb, serial: serial, defaults: defaults)
            }
            _ = try? await adb.removeReverse(remote: abstractName, serial: serial)
            if shouldCleanupMic {
                _ = try? await adb.removeReverse(remote: micAbstract, serial: serial)
                _ = try? await adb.shell(
                    ["pkill -f '[a]dbble_mic_' || true"], serial: serial)
            }
            if shouldCleanupVoip {
                _ = try? await adb.removeReverse(remote: voipAbstract, serial: serial)
                _ = try? await adb.shell(
                    ["pkill -f '[a]dbble_voip_' || true"], serial: serial)
            }
            _ = try? await adb.shell(
                ["pkill -f 'scid=\(scidHex)' || true"], serial: serial)
        }
        stateLock.lock()
        cleanupTask = task
        stateLock.unlock()
    }

    func teardownDecoder() {
        queue.async { [weak self] in
            guard let self else { return }
            if let session {
                VTDecompressionSessionInvalidate(session)
                self.session = nil
            }
            self.format = nil
        }
    }

    // MARK: - Listener

    static func makeLowLatencyParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: nil, tcp: tcp)
    }

    func listen() async throws -> UInt16 {
        // Ephemeral port: the reverse tunnel is registered with it before
        // the server launches, so readiness never races the mapping.
        let listener = try NWListener(using: Self.makeLowLatencyParameters(), on: .any)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // State updates arrive serially on `queue`, so `resumed`
            // needs no lock beyond the listener's own delivery.
            var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume()
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        guard let port = listener.port else { throw StreamError.missingServerJar }
        return port.rawValue
    }

    /// Second listener for the Mac-mic tunnel (separate from the scrcpy
    /// listener). The phone injector connects through its own adb reverse.
    func listenMic(run: Int) async throws -> UInt16 {
        let listener = try NWListener(using: Self.makeLowLatencyParameters(), on: .any)
        stateLock.lock()
        micListener = listener
        stateLock.unlock()
        listener.newConnectionHandler = { [weak self] connection in
            self?.acceptMic(connection, run: run)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume()
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        guard let port = listener.port else { throw StreamError.micUnavailable }
        return port.rawValue
    }

    func acceptMic(_ connection: NWConnection, run: Int) {
        guard isCurrent(run) else {
            connection.cancel()
            return
        }
        stateLock.lock()
        let alreadyConnected = micConnection != nil
        if !alreadyConnected {
            micConnection = connection
            micPendingSends = 0
        }
        stateLock.unlock()
        guard !alreadyConnected else {
            connection.cancel()
            return
        }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error):
                PersistentLogStore.shared.log(
                    "mirror · mic channel failed: \(error.localizedDescription)")
                self?.stopMicChannel(run: run)
            case .cancelled:
                self?.stopMicChannel(run: run)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveMicControl(connection, run: run)
        PersistentLogStore.shared.log("mirror · mic channel ready (awaiting Android mic demand)")
    }

    /// Reads 1-byte demand signals from `MicInjector` (`1` = Android app is
    /// recording, `0` = idle) and gates `MirrorMicCapture` accordingly.
}
