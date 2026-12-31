import Foundation

/// Reads system Now Playing (any app) via private MediaRemote, through a
/// long-lived `/usr/bin/python3` helper subprocess printing JSON lines.
/// Why: compiled/signed binaries get nil from MRMediaRemoteGetNowPlayingInfo
/// on macOS 15.4+ (entitlement gate), whereas Apple-signed tool binaries
/// (TeamIdentifier=59GAB85EFG) do not — verified live on macOS 27.3.
/// Using python3 (~5 MB footprint) instead of swift-frontend -interpret
/// (~61 MB) saves ~56 MB of resident memory. Helper is event-only (change
/// notification -> one fetch -> one line), commands ride its stdin.
/// shortcut: helper needs /usr/bin/python3 (Command Line Tools); if missing,
/// mirror logs unavailable and stays off.
final class MediaRemoteSource {
    struct Info: Equatable {
        var title: String
        var artist: String
        var playing: Bool
        var posSec: Int
        var durSec: Int
        var bundleID: String = ""
        /// Playback rate and epoch timestamp of `posSec` so callers can
        /// extrapolate live elapsed time without polling the helper.
        var sampleRate: Double = 0
        var sampleTimestamp: Double = 0
        var samplePos: Double = 0

        /// Current playback position extrapolated from sample time while playing.
        func currentPosSec(at now: TimeInterval = Date().timeIntervalSince1970) -> Int {
            guard sampleRate > 0, sampleTimestamp > 0 else { return posSec }
            let base = samplePos > 0 ? samplePos : Double(posSec)
            var pos = base + max(0, now - sampleTimestamp) * sampleRate
            if durSec > 0 { pos = min(pos, Double(durSec)) }
            return max(0, Int(pos))
        }
    }

    /// Fired on main queue with the latest info, or nil when nothing plays.
    var onInfo: ((Info?) -> Void)?

    private var process: Process?
    private var stdin: FileHandle?
    private var stdoutHandle: FileHandle?
    private var buffer = Data()
    private let lock = NSLock()
    /// True between start() and stop(); a dead helper respawns (5s delay
    /// bounds a crash-loop to one swift spawn per 5s) only while set.
    private var shouldRun = false
    /// True when the helper was started only for `fetchOnce`; stops after the
    /// fetch lands or times out so an unused helper never stays resident.
    private var oneShot = false

    func start() {
        shouldRun = true
        oneShot = false
        guard process == nil else { return }
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { return }
        let script = Self.helperScriptURL()
        let dir = script.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let desired = Data(mediaRemoteHelperScript.utf8)
        if (try? Data(contentsOf: script)) != desired {
            try? desired.write(to: script, options: .atomic)
        }
        guard FileManager.default.fileExists(atPath: script.path) else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: python)
        proc.arguments = ["-u", script.path]
        let outPipe = Pipe()
        let inPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardInput = inPipe
        proc.standardError = FileHandle.nullDevice
        stdoutHandle = outPipe.fileHandleForReading
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            DispatchQueue.main.async { self?.consume(data) }
        }
        proc.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, self.process === finished else { return }
                self.process = nil
                self.stdin = nil
                self.stdoutHandle?.readabilityHandler = nil
                self.stdoutHandle = nil
                self.onInfo?(nil)
                self.drainPendingFetches(with: nil)
                if self.shouldRun {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                        guard let self, self.shouldRun, self.process == nil else { return }
                        self.start()
                    }
                }
            }
        }
        process = proc
        do {
            try proc.run()
        } catch {
            proc.terminationHandler = nil
            outPipe.fileHandleForReading.readabilityHandler = nil
            stdoutHandle = nil
            process = nil
            return
        }
        stdin = inPipe.fileHandleForWriting
    }

    func stop() {
        shouldRun = false
        oneShot = false
        stdoutHandle?.readabilityHandler = nil
        stdoutHandle = nil
        lock.lock()
        let proc = process
        process = nil
        let input = stdin
        stdin = nil
        lock.unlock()
        try? input?.close()
        proc?.terminate()
    }

    func send(_ cmd: String) {
        guard ["play", "pause", "next", "prev"].contains(cmd) else { return }
        writeLine(cmd)
    }

    /// Ask the helper for a fresh info emit (e.g. after BLE reconnect).
    /// A dead helper gets one start retry, not a write into the void.
    func refresh() {
        if process == nil, shouldRun { start() }
        writeLine("fetch")
    }

    private struct PendingFetch {
        let id: UUID
        let completion: (Info?) -> Void
    }

    // Main queue only, like the rest of this type's callers.
    private var pendingFetches: [PendingFetch] = []

    /// One fresh emit, starting the helper if needed. Completion fires once
    /// with the next info (nil on timeout). Lets a manual stream tap get a
    /// resume position while both media toggles are off.
    func fetchOnce(completion: @escaping (Info?) -> Void) {
        let id = UUID()
        pendingFetches.append(PendingFetch(id: id, completion: completion))
        let temporary = process == nil && !shouldRun
        if process == nil { start() }
        if temporary {
            // start() flips shouldRun on; a one-shot fetch must not keep it on.
            shouldRun = false
            oneShot = true
        }
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self,
                  let idx = self.pendingFetches.firstIndex(where: { $0.id == id })
            else { return }
            self.pendingFetches.remove(at: idx).completion(nil)
            self.stopIfOneShot()
        }
    }

    private func stopIfOneShot() {
        guard oneShot, !shouldRun, pendingFetches.isEmpty else { return }
        stop()
    }

    private func drainPendingFetches(with info: Info?) {
        let pending = pendingFetches
        pendingFetches.removeAll()
        pending.forEach { $0.completion(info) }
        stopIfOneShot()
    }

    private func writeLine(_ line: String) {
        lock.lock()
        let input = stdin
        lock.unlock()
        guard let fd = input?.fileDescriptor else { return }
        let data = Data("\(line)\n".utf8)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = Darwin.write(fd, base, raw.count)
        }
    }

    // MARK: - Helper plumbing

    private func consume(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[..<nl])
            buffer.removeSubrange(0..<(nl + 1))
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let info = Self.parse(obj)
                self.onInfo?(info)
                self.drainPendingFetches(with: info)
            }
        }
        if buffer.count > 64 * 1024 { buffer.removeAll() }
    }

    private static func parse(_ obj: [String: Any]) -> Info? {
        guard let info = obj["info"] as? [String: Any] else { return nil }
        func str(_ k: String) -> String { info[k] as? String ?? "" }
        func num(_ k: String) -> Double { (info[k] as? NSNumber)?.doubleValue ?? 0 }
        let title = str("kMRMediaRemoteNowPlayingInfoTitle")
        let artist = str("kMRMediaRemoteNowPlayingInfoArtist")
        guard !title.isEmpty || !artist.isEmpty else { return nil }
        let rate = num("kMRMediaRemoteNowPlayingInfoPlaybackRate")
        var pos = num("kMRMediaRemoteNowPlayingInfoElapsedTime")
        let ts = num("kMRMediaRemoteNowPlayingInfoTimestamp") // epoch sec
        let dur = max(0, num("kMRMediaRemoteNowPlayingInfoDuration"))
        // Extrapolate at the reported rate (2x seeks stay honest), clamp to
        // duration so a stale sample never reports past the end.
        let now = Date().timeIntervalSince1970
        if rate > 0, ts > 0 {
            pos += max(0, now - ts) * rate
        }
        if dur > 0 { pos = min(pos, dur) }
        return Info(
            title: title, artist: artist, playing: rate != 0,
            posSec: max(0, Int(pos)), durSec: Int(dur),
            bundleID: obj["bundleID"] as? String ?? "",
            sampleRate: rate > 0 ? rate : 0,
            sampleTimestamp: rate > 0 ? now : 0,
            samplePos: rate > 0 ? pos : 0)
    }

    private static func helperScriptURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AdbBle", isDirectory: true)
            .appendingPathComponent("mr-helper.py")
    }

}
