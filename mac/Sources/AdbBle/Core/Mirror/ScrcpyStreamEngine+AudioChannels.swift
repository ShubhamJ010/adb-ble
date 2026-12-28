import CoreMedia
import CoreVideo
import Foundation
import Network
import VideoToolbox

extension ScrcpyStreamEngine {
    func receiveMicControl(_ connection: NWConnection, run: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] data, _, isComplete, error in
            guard let self, self.isCurrent(run) else { return }
            if let data, !data.isEmpty, let latest = data.last {
                self.setMicDemand(active: latest != 0, run: run)
            }
            if error != nil || isComplete {
                if data == nil || isComplete {
                    PersistentLogStore.shared.log("mirror · mic channel closed")
                }
                self.stopMicChannel(run: run)
            } else {
                self.receiveMicControl(connection, run: run)
            }
        }
    }

    func setMicDemand(active: Bool, run: Int) {
        guard isCurrent(run) else { return }
        if active {
            stateLock.lock()
            let alreadyActive = micCapture != nil
            guard !alreadyActive, micConnection != nil else {
                stateLock.unlock()
                return
            }
            let capture = MirrorMicCapture()
            micCapture = capture
            let stateHandler = onMicStateChange
            let levelHandler = onMicLevel
            stateLock.unlock()
            capture.start(
                onPCM: { [weak self] pcm in self?.sendMicPCM(pcm, run: run) },
                onLevel: { [weak self] level in
                    guard let self, self.isCurrent(run) else { return }
                    levelHandler?(level)
                },
                onReady: { [weak self] in
                    guard let self, self.isCurrent(run) else { return }
                    stateHandler?(true)
                },
                onError: { [weak self] message in
                    PersistentLogStore.shared.log("mirror · mic: \(message)")
                    self?.queue.async { [weak self] in self?.stopMicChannel(run: run) }
                })
        } else {
            stateLock.lock()
            let capture = micCapture
            micCapture = nil
            micPendingSends = 0
            let stateHandler = onMicStateChange
            stateLock.unlock()
            capture?.stop()
            if capture != nil {
                stateHandler?(false)
            }
        }
    }

    /// Sends one realtime PCM frame, dropping frames when the bounded send
    /// queue is full so latency never accumulates on a stalled link.
    func sendMicPCM(_ pcm: Data, run: Int) {
        guard !pcm.isEmpty, isCurrent(run) else { return }
        let framed = MirrorMicCapture.frame(pcm)
        stateLock.lock()
        guard let connection = micConnection, micPendingSends < Self.maxPendingMicFrames else {
            stateLock.unlock()
            return
        }
        micPendingSends += 1
        stateLock.unlock()
        connection.send(content: framed, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.stateLock.lock()
            self.micPendingSends = max(0, self.micPendingSends - 1)
            self.stateLock.unlock()
            if error != nil {
                self.stopMicChannel(run: run)
            }
        })
    }

    /// Tears down the optional mic lane only; the scrcpy stream continues.
    func stopMicChannel(run: Int) {
        queue.async { [weak self] in
            guard let self, self.isCurrent(run) else { return }
            self.stateLock.lock()
            let connection = self.micConnection
            let listener = self.micListener
            let capture = self.micCapture
            let stateHandler = self.onMicStateChange
            self.micConnection = nil
            self.micListener = nil
            self.micCapture = nil
            self.micPendingSends = 0
            self.stateLock.unlock()
            connection?.cancel()
            listener?.cancel()
            capture?.stop()
            if capture != nil {
                stateHandler?(false)
            }
        }
    }

    /// Third listener for the VoIP downlink tunnel (separate from the scrcpy
    /// and mic listeners). The phone sink connects through its own reverse.
    func listenVoip(run: Int) async throws -> UInt16 {
        let listener = try NWListener(using: Self.makeLowLatencyParameters(), on: .any)
        stateLock.lock()
        voipListener = listener
        stateLock.unlock()
        listener.newConnectionHandler = { [weak self] connection in
            self?.acceptVoip(connection, run: run)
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
        guard let port = listener.port else { throw StreamError.voipUnavailable }
        return port.rawValue
    }

    func acceptVoip(_ connection: NWConnection, run: Int) {
        guard isCurrent(run) else {
            connection.cancel()
            return
        }
        stateLock.lock()
        let alreadyConnected = voipConnection != nil
        if !alreadyConnected {
            voipConnection = connection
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
                    "mirror · VoIP audio channel failed: \(error.localizedDescription)")
                self?.stopVoipChannel(run: run)
            case .cancelled:
                self?.stopVoipChannel(run: run)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveVoip(connection, run: run)
        PersistentLogStore.shared.log("mirror · VoIP audio channel ready")
    }

    /// Drains complete `[BE u32 byte count][payload]` frames from `buffer`,
    /// leaving any partial tail. A bad length clears the buffer: framing is
    /// unrecoverable past that point and the sink is trusted local code.
    static func drainVoipFrames(buffer: inout Data) -> [Data] {
        var frames: [Data] = []
        while buffer.count >= 4 {
            let length = UInt32(buffer[buffer.startIndex]) << 24
                | UInt32(buffer[buffer.startIndex + 1]) << 16
                | UInt32(buffer[buffer.startIndex + 2]) << 8
                | UInt32(buffer[buffer.startIndex + 3])
            guard length > 0, length <= maxVoipFrameBytes else {
                buffer.removeAll()
                return frames
            }
            guard buffer.count >= 4 + Int(length) else { break }
            let base = buffer.startIndex
            frames.append(buffer.subdata(in: (base + 4)..<(base + 4 + Int(length))))
            buffer.removeFirst(4 + Int(length))
        }
        return frames
    }

    /// Reads framed VoIP PCM (queue-confined) and hands each frame to the
    /// raw-PCM playback path; scrcpy's own audio keeps its AAC path.
    func receiveVoip(_ connection: NWConnection, run: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, self.isCurrent(run) else { return }
            if let data, !data.isEmpty {
                self.voipBuffer.append(data)
                if self.voipBuffer.count > Self.maxVoipBufferedBytes {
                    self.voipBuffer.removeAll()
                } else {
                    let handler = self.onVoipAudio
                    for frame in Self.drainVoipFrames(buffer: &self.voipBuffer) {
                        handler?(frame)
                    }
                }
            }
            if error != nil || isComplete {
                if data == nil || isComplete {
                    PersistentLogStore.shared.log("mirror · VoIP audio channel closed")
                }
                self.stopVoipChannel(run: run)
            } else {
                self.receiveVoip(connection, run: run)
            }
        }
    }

    /// Tears down the optional VoIP lane only; the stream continues.
    func stopVoipChannel(run: Int) {
        queue.async { [weak self] in
            guard let self, self.isCurrent(run) else { return }
            self.stateLock.lock()
            let connection = self.voipConnection
            let listener = self.voipListener
            self.voipConnection = nil
            self.voipListener = nil
            self.stateLock.unlock()
            self.voipBuffer = Data()
            connection?.cancel()
            listener?.cancel()
        }
    }

    func currentGeneration() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation
    }

    func currentIsAudioOnly() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return audioOnly
    }

    func accept(_ connection: NWConnection) {
        let run = currentGeneration()
        // scrcpy opens exactly three sockets (video + audio + control).
        // Each gets its own parser — shared framing let the silent control
        // socket's bytes corrupt video. Anything beyond three: not ours.
        let isAudioOnly = currentIsAudioOnly()
        let maxConnections = isAudioOnly ? 1 : 3
        guard connections.count < maxConnections else {
            connection.cancel()
            return
        }
        // Callbacks arrive on `queue`; the generation check keeps a stopped
        // run from feeding the parser or decoder.
        let order = connections.count
        let state = ConnState(connection: connection)
        connections.append(state)
        if !isAudioOnly, order == 2 {
            state.kind = .control
            stateLock.lock()
            controlConnection = connection
            let waiters = controlWaiters
            controlWaiters.removeAll()
            let shouldTurnOff = startScreenOff
            didTurnDisplayOff = shouldTurnOff
            let targetPackage = singleAppPackage
            let attachNow = targetPackage == nil
            if attachNow { uhidAttached = true }
            stateLock.unlock()
            waiters.forEach { $0.resume() }
            if attachNow {
                connection.send(
                    content: ScrcpyControlMessage.uhidCreate(
                        name: "AdbBle Keyboard",
                        descriptor: MirrorKeyboard.hidReportDescriptor),
                    completion: .contentProcessed { _ in })
            }
            if shouldTurnOff {
                connection.send(
                    content: ScrcpyControlMessage.setDisplayPower(on: false),
                    completion: .contentProcessed { _ in })
            }
            if let targetPackage {
                connection.send(
                    content: ScrcpyControlMessage.startApp(package: targetPackage),
                    completion: .contentProcessed { _ in })
                PersistentLogStore.shared.log("mirror · single-app launch \(targetPackage)")
            }
            PersistentLogStore.shared.log("mirror · input channel ready")
        }
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                self?.finish(run: run, message: "Mirror stream ended: \(error.localizedDescription)")
            }
        }
        connection.start(queue: queue)
        receiveSocket(state, run: run)
    }

    func receiveSocket(_ state: ConnState, run: Int) {
        state.connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [weak self] data, _, isComplete, error in
            guard let self, self.isCurrent(run) else { return }
            if let data, !data.isEmpty {
                self.feedSocket(state, data: data, run: run)
                guard self.isCurrent(run) else { return }
            }
            if let error {
                self.finish(run: run, message: "Mirror stream ended: \(error.localizedDescription)")
            } else if isComplete {
                self.finish(run: run, message: "Mirror stream ended")
            } else {
                self.receiveSocket(state, run: run)
            }
        }
    }

    /// Classify on first bytes (audio codec id vs 80-byte video
    /// handshake), then feed the socket's own parser and route packets:
    /// video -> decoder, raw audio -> player sink, anything else dropped.
}
