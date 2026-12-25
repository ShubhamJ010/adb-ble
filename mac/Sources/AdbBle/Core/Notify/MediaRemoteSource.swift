import Foundation

/// Reads system Now Playing (any app) via private MediaRemote, through a
/// long-lived `/usr/bin/swift` helper subprocess printing JSON lines.
/// Why: compiled/signed binaries get nil from MRMediaRemoteGetNowPlayingInfo
/// on macOS 15.4+ (entitlement gate), but the Apple-signed swift driver does
/// not — verified live on macOS 27. Helper is event-only (change
/// notification -> one fetch -> one line), commands ride its stdin.
/// shortcut: helper needs Command Line Tools' swift at /usr/bin/swift;
/// if missing, mirror logs unavailable and stays off.
final class MediaRemoteSource {
    struct Info: Equatable {
        var title: String
        var artist: String
        var playing: Bool
        var posSec: Int
        var durSec: Int
        var bundleID: String = ""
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

    func start() {
        guard process == nil else { return }
        shouldRun = true
        let swift = "/usr/bin/swift"
        guard FileManager.default.isExecutableFile(atPath: swift) else { return }
        let script = Self.helperScriptURL()
        try? FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        let desired = Data(Self.helperScript.utf8)
        if (try? Data(contentsOf: script)) != desired {
            try? desired.write(to: script, options: .atomic)
        }
        guard FileManager.default.fileExists(atPath: script.path) else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: swift)
        proc.arguments = [script.path]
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
        if process == nil { start() }
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self,
                  let idx = self.pendingFetches.firstIndex(where: { $0.id == id })
            else { return }
            self.pendingFetches.remove(at: idx).completion(nil)
        }
    }

    private func drainPendingFetches(with info: Info?) {
        let pending = pendingFetches
        pendingFetches.removeAll()
        pending.forEach { $0.completion(info) }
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
        if rate > 0, ts > 0 {
            pos += max(0, Date().timeIntervalSince1970 - ts) * rate
        }
        if dur > 0 { pos = min(pos, dur) }
        return Info(
            title: title, artist: artist, playing: rate != 0,
            posSec: max(0, Int(pos)), durSec: Int(dur),
            bundleID: obj["bundleID"] as? String ?? "")
    }

    private static func helperScriptURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AdbBle", isDirectory: true)
            .appendingPathComponent("mr-helper.swift")
    }

    private static let helperScript = """
    import Foundation
    let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW)!
    typealias GetFn = @convention(c) (DispatchQueue, @escaping (CFDictionary?) -> Void) -> Void
    typealias GetClientFn = @convention(c) (DispatchQueue, @escaping (AnyObject?) -> Void) -> Void
    typealias RegFn = @convention(c) (DispatchQueue) -> Void
    typealias SendFn = @convention(c) (UInt32, CFTypeRef?) -> Void
    let getFn = unsafeBitCast(dlsym(handle, "MRMediaRemoteGetNowPlayingInfo")!, to: GetFn.self)
    let getClientSym = dlsym(handle, "MRMediaRemoteGetNowPlayingClient")
    let getClientFn = getClientSym.map { unsafeBitCast($0, to: GetClientFn.self) }
    let sendFn = unsafeBitCast(dlsym(handle, "MRMediaRemoteSendCommand")!, to: SendFn.self)
    let emitLock = NSLock()
    func writePayload(_ payload: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            emitLock.lock()
            FileHandle.standardOutput.write(data + Data([0x0A]))
            emitLock.unlock()
        }
    }
    func emit(_ dict: CFDictionary?, bundleID: String?) {
        var payload: [String: Any] = ["info": NSNull()]
        if let bundleID, !bundleID.isEmpty { payload["bundleID"] = bundleID }
        if let m = dict as? [String: Any] {
            var clean: [String: Any] = [:]
            for (k, v) in m {
                if let d = v as? Date { clean[k] = d.timeIntervalSince1970 }
                else if v is String || v is NSNumber { clean[k] = v }
            }
            if !clean.isEmpty { payload["info"] = clean }
        }
        writePayload(payload)
    }
    func fetch() {
        getFn(.global()) { info in
            guard let getClientFn else { emit(info, bundleID: nil); return }
            getClientFn(.global()) { client in
                var bid: String?
                let sel = NSSelectorFromString("bundleIdentifier")
                if let client, client.responds(to: sel) {
                    bid = client.perform(sel)?.takeUnretainedValue() as? String
                }
                emit(info, bundleID: bid)
            }
        }
    }
    let reg = unsafeBitCast(dlsym(handle, "MRMediaRemoteRegisterForNowPlayingNotifications")!, to: RegFn.self)
    reg(.global())
    _ = NotificationCenter.default.addObserver(forName: NSNotification.Name("kMRMediaRemoteNowPlayingInfoDidChangeNotification"), object: nil, queue: OperationQueue()) { _ in fetch() }
    FileHandle.standardInput.readabilityHandler = { h in
        let data = h.availableData
        if data.isEmpty { exit(0) }
        for piece in String(decoding: data, as: UTF8.self).split(separator: "\\n") {
            let cmd = piece.trimmingCharacters(in: .whitespaces)
            if cmd == "fetch" { fetch(); continue }
            let raw: UInt32 = cmd == "play" ? 0 : cmd == "pause" ? 1 : cmd == "next" ? 4 : cmd == "prev" ? 5 : 99
            if raw != 99 { sendFn(raw, nil) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { fetch() }
    }
    fetch()
    RunLoop.main.run()
    """
}
