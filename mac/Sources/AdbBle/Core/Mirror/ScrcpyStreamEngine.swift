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
    enum StreamError: LocalizedError {
        case missingServerJar

        var errorDescription: String? {
            "scrcpy-server not found next to the scrcpy install"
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
    private var serial = ""
    private var scid: UInt32 = 0

    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var parser: ScrcpyStreamParser?
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    init(adb: AdbRunning) {
        self.adb = adb
    }

    func start(
        install: ScrcpyInstall,
        serial: String,
        onExit: @escaping (String?) -> Void,
        onFrame: @escaping (CVPixelBuffer) -> Void
    ) throws {
        guard let jar = install.serverJarPath else { throw StreamError.missingServerJar }
        stop()
        self.onExit = onExit
        self.onFrame = onFrame
        self.serial = serial
        // The server parses scid as a signed Java int: keep it positive.
        scid = UInt32.random(in: 1...0x7FFF_FFFF)
        stateLock.lock()
        generation &+= 1
        exitReported = false
        let run = generation
        stateLock.unlock()
        parser = ScrcpyStreamParser()

        // ScrcpyLocator already reduced --version to the bare token.
        let version = install.version.isEmpty || install.version == "unknown" ? "5.0.1" : install.version
        let abstractName = String(format: "scrcpy_%08x", scid)
        let adb = self.adb
        Task { [weak self] in
            do {
                _ = try await adb.push(local: jar, remote: Self.remoteJar, serial: serial)
                guard let self, self.isCurrent(run) else { return }
                let port = try await self.listen()
                guard self.isCurrent(run) else { return }
                _ = try await adb.reverse(
                    remote: abstractName, localPort: Int(port), serial: serial)
                guard self.isCurrent(run) else { return }
                let command = """
                CLASSPATH=\(Self.remoteJar) app_process / com.genymobile.scrcpy.Server \(version) \
                scid=\(String(format: "%08x", self.scid)) log_level=info \
                video_bit_rate=8000000 audio=false \
                max_size=1080 max_fps=60 \
                clipboard_autosync=false > \(Self.remoteLog) 2>&1 & echo started
                """
                _ = try await adb.shell([command], serial: serial)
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
        queue.async {
            listener?.cancel()
            connections.forEach { $0.cancel() }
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

    private func cleanUpRemote() {
        guard !serial.isEmpty else { return }
        let adb = self.adb
        let serial = self.serial
        let abstractName = String(format: "scrcpy_%08x", scid)
        Task {
            _ = try? await adb.removeReverse(remote: abstractName, serial: serial)
            _ = try? await adb.shell(
                ["pkill -f 'com.genymobile.scrcpy.Serve[r]' || true"], serial: serial)
        }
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
        // Callbacks arrive on `queue`; the generation check keeps a stopped
        // run from feeding the parser or decoder.
        connections.append(connection)
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                self?.finish(run: run, message: "Mirror stream ended: \(error.localizedDescription)")
            }
        }
        connection.start(queue: queue)
        // Both sockets feed the parser: the control socket stays silent
        // (input rides `adb shell`), so whichever carries the handshake
        // simply wins; order never matters.
        receiveVideo(connection, run: run)
    }

    private func receiveVideo(_ connection: NWConnection, run: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [weak self] data, _, isComplete, error in
            guard let self, self.isCurrent(run) else { return }
            if let data, !data.isEmpty {
                for packet in self.parser?.feed(data) ?? [] {
                    self.handle(packet, run: run)
                }
            }
            if let error {
                self.finish(run: run, message: "Mirror stream ended: \(error.localizedDescription)")
            } else if isComplete {
                self.finish(run: run, message: "Mirror stream ended")
            } else {
                self.receiveVideo(connection, run: run)
            }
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
        let nals = annexBNALs(config)
        guard let sps = nals.first(where: { ($0.first ?? 0) & 0x1F == 7 }),
              let pps = nals.first(where: { ($0.first ?? 0) & 0x1F == 8 })
        else { return nil }
        let spsData = Data(sps)
        let ppsData = Data(pps)
        var format: CMVideoFormatDescription?
        var status: OSStatus = -1
        spsData.withUnsafeBytes { spsPtr in
            ppsData.withUnsafeBytes { ppsPtr in
                let pointers = [
                    spsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    ppsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                ]
                status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: [spsData.count, ppsData.count],
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format)
            }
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

    /// Annex-B bytes to NAL units without start codes.
    private static func annexBNALs(_ data: Data) -> [[UInt8]] {
        var nals: [[UInt8]] = []
        var start = data.startIndex
        var i = data.startIndex
        while i + 4 <= data.endIndex {
            if data[i] == 0, data[i + 1] == 0, data[i + 2] == 0, data[i + 3] == 1 {
                if i > start { nals.append(Array(data[start..<i])) }
                start = i + 4
                i += 4
            } else {
                i += 1
            }
        }
        if start < data.endIndex { nals.append(Array(data[start..<data.endIndex])) }
        return nals
    }

    /// Annex-B access unit to AVCC (4-byte length-prefixed NALs), via the
    /// same splitter the config path uses.
    private static func annexBToAVCC(_ payload: Data) -> Data {
        var out = Data()
        for nal in annexBNALs(payload) {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(contentsOf: nal)
        }
        return out
    }
}
