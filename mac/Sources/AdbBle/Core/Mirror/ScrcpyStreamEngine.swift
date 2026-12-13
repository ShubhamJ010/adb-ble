import CoreMedia
import CoreVideo
import Foundation
import Network
import VideoToolbox

/// Runs the scrcpy server ourselves and decodes its H.264 stream in-window:
/// push the server jar, reverse-tunnel a local listener to the phone, launch
/// the server with the client's exact arguments, parse the video socket and
/// feed VideoToolbox. No scrcpy window appears; input still rides the
/// existing `adb shell` path, so the control socket is accepted and ignored.
///
/// The wire format was verified against scrcpy-server 5.0.1 on a real
/// device (see `ScrcpyStreamParser`). The process engine remains the
/// fallback when this engine cannot start.
final class ScrcpyStreamEngine {
    enum StreamError: LocalizedError, Equatable {
        case missingServerJar
        case unsupportedVersion(String)

        var errorDescription: String? {
            switch self {
            case .missingServerJar:
                "scrcpy-server not found next to the scrcpy install"
            case .unsupportedVersion(let version):
                "scrcpy \(version.isEmpty ? "unknown" : version) is not supported — mirror needs scrcpy 5.x"
            }
        }
    }

    private static let remoteJar = "/data/local/tmp/scrcpy-server.jar"
    private static let remoteLog = "/data/local/tmp/scrcpy.log"

    private let adb: AdbRunning
    private let queue = DispatchQueue(label: "adbble.mirror-stream", qos: .userInitiated)

    private let stateLock = NSLock()
    private var generation = 0
    private var exitReported = false

    private var onExit: ((String?) -> Void)?
    private var onFrame: ((CVPixelBuffer) -> Void)?
    private var onAudio: ((Data) -> Void)?
    private var serial = ""
    private var scid: UInt32 = 0

    private var listener: NWListener?
    /// One parser per socket: video/audio/control connections must never
    /// interleave bytes into a shared framing state.
    private var connections: [ConnState] = []

    /// Per-socket classification state. The server opens video, audio and
    /// control sockets that accept in connection order, but we classify
    /// by the bytes each socket actually sends (audio starts with its
    /// 4-byte codec id, video with the 80-byte device handshake) instead
    /// of trusting order. The control socket is silent — it stays
    /// unclassified and its (nonexistent) bytes are never read as media.
    private final class ConnState {
        let connection: NWConnection
        var kind: SocketKind = .unclassified
        var parser: ScrcpyStreamParser?
        var pending = Data()

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    enum SocketKind {
        case video
        case audio
        /// Audio socket speaking a codec we did not ask for: drain
        /// silently so video is unaffected.
        case discard
        case unclassified
    }

    static let rawAudioCodecId: UInt32 = 0x0072_6177
    private static let otherAudioCodecIds: [UInt32] = [0x6F70_7573, 0x0061_6163, 0x666C_6163]

    /// Decide a socket's kind from its first bytes; nil = not enough yet.
    static func classifySocket(firstBytes: Data) -> SocketKind? {
        if firstBytes.count >= 4 {
            let id = firstBytes.withUnsafeBytes {
                UInt32(bigEndian: $0.load(as: UInt32.self))
            }
            if id == rawAudioCodecId { return .audio }
            if otherAudioCodecIds.contains(id) { return .discard }
        }
        if firstBytes.count >= ScrcpyStreamParser.videoHandshakeLength {
            return .video
        }
        return nil
    }
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    /// Serializes phone cleanup across restarts: a new run awaits the
    /// previous run's cleanup instead of racing it.
    private var cleanupTask: Task<Void, Never>?
    /// Startup watchdog (queue-confined): 10s to first packet, then off.
    private var watchdogItem: DispatchWorkItem?
    private var lastPacketAt: TimeInterval = 0
    private var sawPacket = false

    init(adb: AdbRunning) {
        self.adb = adb
    }

    func start(
        install: ScrcpyInstall,
        serial: String,
        onExit: @escaping (String?) -> Void,
        onFrame: @escaping (CVPixelBuffer) -> Void,
        onAudio: @escaping (Data) -> Void = { _ in }
    ) throws {
        guard install.isSupportedVersion else {
            throw StreamError.unsupportedVersion(install.version)
        }
        guard let jar = install.serverJarPath else { throw StreamError.missingServerJar }
        stop()
        self.onExit = onExit
        self.onFrame = onFrame
        self.onAudio = onAudio
        self.serial = serial
        // The server parses scid as a signed Java int: keep it positive.
        scid = UInt32.random(in: 1...0x7FFF_FFFF)
        stateLock.lock()
        generation &+= 1
        exitReported = false
        let run = generation
        let priorCleanup = cleanupTask
        stateLock.unlock()

        let version = install.version
        let abstractName = String(format: "scrcpy_%08x", scid)
        let adb = self.adb
        Task { [weak self] in
            do {
                // A restart must not race the previous run's cleanup
                // (removeReverse/pkill) into killing this run.
                await priorCleanup?.value
                guard let self, self.isCurrent(run) else { return }
                if !(try await Self.remoteJarIsCurrent(jar: jar, adb: adb, serial: serial)) {
                    _ = try await adb.push(local: jar, remote: Self.remoteJar, serial: serial)
                }
                guard self.isCurrent(run) else { return }
                let port = try await self.listen()
                guard self.isCurrent(run) else { return }
                _ = try await adb.reverse(
                    remote: abstractName, localPort: Int(port), serial: serial)
                guard self.isCurrent(run) else { return }
                let command = """
                CLASSPATH=\(Self.remoteJar) app_process / com.genymobile.scrcpy.Server \(version) \
                scid=\(String(format: "%08x", self.scid)) log_level=info \
                video_bit_rate=8000000 audio=true audio_codec=raw \
                max_size=1080 max_fps=60 \
                clipboard_autosync=false > \(Self.remoteLog) 2>&1 & echo started
                """
                _ = try await adb.shell([command], serial: serial)
                // Server launched: 10s to first packet from here. Pre-launch
                // hangs are bounded by the adb timeouts above instead.
                guard self.isCurrent(run) else { return }
                self.armWatchdog(run: run)
            } catch {
                self?.finish(run: run, message: "Mirror stream failed: \(error.localizedDescription)")
            }
        }
    }

    func stop() {
        finish(message: nil)
    }

    // MARK: - Lifecycle

    private func isCurrent(_ run: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation == run
    }

    /// `run == nil` is the unconditional user stop; a numbered run only
    /// finishes itself, so a stale socket cannot kill a newer mirror.
    private func finish(run: Int? = nil, message: String?) {
        if let run, !isCurrent(run) { return }
        stateLock.lock()
        generation &+= 1
        let listener = self.listener
        let connections = self.connections
        self.listener = nil
        self.connections = []
        stateLock.unlock()
        queue.async { [weak self] in
            listener?.cancel()
            connections.forEach { $0.connection.cancel() }
            self?.watchdogItem?.cancel()
            self?.watchdogItem = nil
        }
        teardownDecoder()
        reportExit(message)
        cleanUpRemote()
    }

    private func reportExit(_ message: String?) {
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
    private static func remoteJarIsCurrent(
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

    private func armWatchdog(run: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.sawPacket = false
            self.lastPacketAt = ProcessInfo.processInfo.systemUptime
            self.scheduleWatchdog(run: run)
        }
    }

    static let startupTimeout: TimeInterval = 10

    /// Startup-only deadline. Once any packet has arrived the stream is
    /// live, and packet silence is normal: scrcpy-server captures nothing
    /// while the phone screen is static, so a live idle limit kills a
    /// healthy mirror seconds after it starts. A dead socket still ends
    /// the run via the connection handlers — silence alone never does.
    static func shouldFailStartup(sawPacket: Bool, idleSeconds: TimeInterval) -> Bool {
        !sawPacket && idleSeconds >= startupTimeout
    }

    /// Queue-confined. One 1s tick re-arms itself until the first packet,
    /// then stops for good — no polling of the phone, just a local deadline.
    private func scheduleWatchdog(run: Int) {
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

    private func touchPacket() {
        lastPacketAt = ProcessInfo.processInfo.systemUptime
        sawPacket = true
    }

    private func cleanUpRemote() {
        guard !serial.isEmpty else { return }
        let adb = self.adb
        let serial = self.serial
        let abstractName = String(format: "scrcpy_%08x", scid)
        // Scope the kill to this run's scid: a bare pattern would kill an
        // unrelated scrcpy the user runs themselves.
        let scidHex = String(format: "%08x", scid)
        let task = Task {
            _ = try? await adb.removeReverse(remote: abstractName, serial: serial)
            _ = try? await adb.shell(
                ["pkill -f 'scid=\(scidHex)' || true"], serial: serial)
        }
        stateLock.lock()
        cleanupTask = task
        stateLock.unlock()
    }

    private func teardownDecoder() {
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

    private func listen() async throws -> UInt16 {
        // Ephemeral port: the reverse tunnel is registered with it before
        // the server launches, so readiness never races the mapping.
        let listener = try NWListener(using: .tcp, on: .any)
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

    private func currentGeneration() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation
    }

    private func accept(_ connection: NWConnection) {
        let run = currentGeneration()
        // scrcpy opens exactly three sockets (video + audio + control).
        // Each gets its own parser — shared framing let the silent control
        // socket's bytes corrupt video. Anything beyond three: not ours.
        guard connections.count < 3 else {
            connection.cancel()
            return
        }
        // Callbacks arrive on `queue`; the generation check keeps a stopped
        // run from feeding the parser or decoder.
        let state = ConnState(connection: connection)
        connections.append(state)
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                self?.finish(run: run, message: "Mirror stream ended: \(error.localizedDescription)")
            }
        }
        connection.start(queue: queue)
        receiveSocket(state, run: run)
    }

    private func receiveSocket(_ state: ConnState, run: Int) {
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
    private func feedSocket(_ state: ConnState, data: Data, run: Int) {
        if state.parser == nil {
            state.pending.append(data)
            guard let kind = Self.classifySocket(firstBytes: state.pending) else { return }
            switch kind {
            case .video:
                state.kind = .video
                state.parser = ScrcpyStreamParser(handshakeLength: ScrcpyStreamParser.videoHandshakeLength)
            case .audio:
                state.kind = .audio
                state.parser = ScrcpyStreamParser(handshakeLength: ScrcpyStreamParser.audioHandshakeLength)
            case .discard:
                state.kind = .discard
                state.parser = ScrcpyStreamParser(handshakeLength: ScrcpyStreamParser.audioHandshakeLength)
            case .unclassified:
                break // classifySocket never returns this; pending waits
            }
        }
        guard let parser = state.parser else { return }
        let toFeed = state.pending.isEmpty ? data : { let p = state.pending; state.pending.removeAll(keepingCapacity: true); return p }()
        let packets = parser.feed(toFeed)
        if let failure = parser.failure {
            // A garbled audio socket must not kill video; a garbled video
            // socket is the stream itself.
            if state.kind == .video {
                finish(run: run, message: "Mirror stream ended: \(failure)")
            }
            return
        }
        if !packets.isEmpty { touchPacket() }
        switch state.kind {
        case .video:
            for packet in packets { handle(packet, run: run) }
        case .audio:
            let onAudio = onAudio
            for packet in packets {
                if case .media(let payload, _, _) = packet {
                    onAudio?(payload)
                }
                // .config carries no PCM for raw (format is fixed).
            }
        case .discard, .unclassified:
            break
        }
    }

    // MARK: - Decoding

    private func handle(_ packet: ScrcpyPacket, run: Int) {
        switch packet {
        case .config(let annexB):
            makeSession(config: annexB, run: run)
        case .media(let annexB, let ptsUs, _):
            decode(annexB, ptsUs: ptsUs, run: run)
        }
    }

    private func makeSession(config: Data, run: Int) {
        guard isCurrent(run), let sessionPair = Self.makeFormatAndSession(config: config) else {
            if isCurrent(run) {
                finish(run: run, message: "Mirror stream ended: bad video config")
            }
            return
        }
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        format = sessionPair.format
        session = sessionPair.session
    }

    private func decode(_ annexB: Data, ptsUs: UInt64, run: Int) {
        guard let session, let format, isCurrent(run) else { return }
        let avcc = Self.annexBToAVCC(annexB)
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: avcc.count, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { return }
        status = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block,
                offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard status == noErr else { return }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid)
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: [avcc.count], sampleBufferOut: &sample)
        guard status == noErr, let sample else { return }
        let onFrame = self.onFrame
        _ = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _, _ in
            guard status == noErr, let imageBuffer, let self, self.isCurrent(run) else { return }
            DispatchQueue.main.async { onFrame?(imageBuffer) }
        }
    }

    private static func makeFormatAndSession(
        config: Data
    ) -> (format: CMVideoFormatDescription, session: VTDecompressionSession)? {
        // Ranges into `config`, no per-NAL copies: parameter-set pointers
        // address straight into the original buffer during this sync call.
        let nals = annexBNALRanges(config)
        guard let sps = nals.first(where: { (config[$0.lowerBound] & 0x1F) == 7 }),
              let pps = nals.first(where: { (config[$0.lowerBound] & 0x1F) == 8 })
        else { return nil }
        var format: CMVideoFormatDescription?
        var status: OSStatus = -1
        config.withUnsafeBytes { raw in
            let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let pointers = [
                base.advanced(by: sps.lowerBound),
                base.advanced(by: pps.lowerBound),
            ]
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: 2,
                parameterSetPointers: pointers,
                parameterSetSizes: [sps.count, pps.count],
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &format)
        }
        guard status == noErr, let format else { return nil }
        var session: VTDecompressionSession?
        status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ] as CFDictionary,
            decompressionSessionOut: &session)
        guard status == noErr, let session else { return nil }
        return (format, session)
    }

    /// Annex-B NAL ranges (start codes excluded), no copies made.
    private static func annexBNALRanges(_ data: Data) -> [Range<Data.Index>] {
        var ranges: [Range<Data.Index>] = []
        var start = data.startIndex
        var i = data.startIndex
        while i + 4 <= data.endIndex {
            if data[i] == 0, data[i + 1] == 0, data[i + 2] == 0, data[i + 3] == 1 {
                if i > start { ranges.append(start..<i) }
                start = i + 4
                i += 4
            } else {
                i += 1
            }
        }
        if start < data.endIndex { ranges.append(start..<data.endIndex) }
        return ranges
    }

    /// Annex-B access unit to AVCC (4-byte length-prefixed NALs). The one
    /// copy is into the output buffer, sized upfront.
    private static func annexBToAVCC(_ payload: Data) -> Data {
        let ranges = annexBNALRanges(payload)
        var out = Data()
        out.reserveCapacity(payload.count + ranges.count * 4)
        for range in ranges {
            var length = UInt32(range.count).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(contentsOf: payload[range])
        }
        return out
    }
}
