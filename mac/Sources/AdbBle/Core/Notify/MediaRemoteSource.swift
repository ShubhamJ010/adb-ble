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
        let desired = Data(Self.helperScript.utf8)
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
            .appendingPathComponent("mr-helper.py")
    }

    private static let helperScript = """
    import ctypes, json, os, sys, threading
    from ctypes import c_void_p, c_int, c_uint32, c_int64, c_double, c_ulong, c_char_p, c_bool, CFUNCTYPE, Structure, POINTER, byref

    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    mr = ctypes.CDLL("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote")
    libobjc = ctypes.CDLL("/usr/lib/libobjc.A.dylib")
    libdisp = ctypes.CDLL("/usr/lib/system/libdispatch.dylib")
    libsystem = ctypes.CDLL("/usr/lib/libSystem.B.dylib")

    _NSConcreteGlobalBlock = c_void_p.in_dll(libsystem, "_NSConcreteGlobalBlock")

    class BlockDesc(Structure):
        _fields_ = [("reserved", c_ulong), ("size", c_ulong)]

    BLOCK_FN = CFUNCTYPE(None, c_void_p, c_void_p)
    class Block(Structure):
        _fields_ = [
            ("isa", c_void_p),
            ("flags", c_int),
            ("reserved", c_int),
            ("invoke", BLOCK_FN),
            ("descriptor", POINTER(BlockDesc)),
        ]

    cf.CFStringCreateWithCString.argtypes = [c_void_p, c_char_p, c_uint32]
    cf.CFStringCreateWithCString.restype = c_void_p
    cf.CFStringGetCString.argtypes = [c_void_p, c_char_p, c_int64, c_uint32]
    cf.CFStringGetCString.restype = c_bool
    cf.CFStringGetLength.argtypes = [c_void_p]
    cf.CFStringGetLength.restype = c_int64
    cf.CFGetTypeID.argtypes = [c_void_p]
    cf.CFGetTypeID.restype = c_ulong
    cf.CFDictionaryGetCount.argtypes = [c_void_p]
    cf.CFDictionaryGetCount.restype = c_int64
    cf.CFDictionaryGetKeysAndValues.argtypes = [c_void_p, POINTER(c_void_p), POINTER(c_void_p)]
    cf.CFNumberGetValue.argtypes = [c_void_p, c_int, c_void_p]
    cf.CFNumberGetValue.restype = c_bool
    cf.CFDateGetAbsoluteTime.argtypes = [c_void_p]
    cf.CFDateGetAbsoluteTime.restype = c_double
    cf.CFBooleanGetValue.argtypes = [c_void_p]
    cf.CFBooleanGetValue.restype = c_bool
    cf.CFNotificationCenterGetLocalCenter.restype = c_void_p
    cf.CFNotificationCenterAddObserver.argtypes = [c_void_p, c_void_p, c_void_p, c_void_p, c_void_p, c_int64]
    cf.CFRunLoopRun.argtypes = []

    libobjc.sel_registerName.argtypes = [c_char_p]
    libobjc.sel_registerName.restype = c_void_p
    libobjc.objc_msgSend.argtypes = [c_void_p, c_void_p]
    libobjc.objc_msgSend.restype = c_void_p
    libobjc.object_getClass.argtypes = [c_void_p]
    libobjc.object_getClass.restype = c_void_p
    libobjc.class_respondsToSelector.argtypes = [c_void_p, c_void_p]
    libobjc.class_respondsToSelector.restype = c_bool

    libdisp.dispatch_get_global_queue.argtypes = [c_int64, c_ulong]
    libdisp.dispatch_get_global_queue.restype = c_void_p
    mr.MRMediaRemoteGetNowPlayingInfo.argtypes = [c_void_p, c_void_p]
    mr.MRMediaRemoteGetNowPlayingClient.argtypes = [c_void_p, c_void_p]
    mr.MRMediaRemoteRegisterForNowPlayingNotifications.argtypes = [c_void_p]
    mr.MRMediaRemoteSendCommand.argtypes = [c_uint32, c_void_p]

    STRING_TID = cf.CFStringGetTypeID()
    NUMBER_TID = cf.CFNumberGetTypeID()
    DATE_TID = cf.CFDateGetTypeID()
    BOOL_TID = cf.CFBooleanGetTypeID()
    UTF8 = 0x08000100
    CF_FLOAT64 = 6
    CF_EPOCH_OFFSET = 978307200.0
    BLOCK_IS_GLOBAL = 1 << 28
    CF_NOTIF_DELIVER_IMMEDIATELY = 4
    CMD_REFETCH_DELAY_SEC = 0.6
    FETCH_STALL_RESET_SEC = 2.0
    SEL_BUNDLE_ID = libobjc.sel_registerName(b"bundleIdentifier")
    Q = libdisp.dispatch_get_global_queue(0, 0)
    DESC = BlockDesc(0, ctypes.sizeof(Block))

    def cf_str(ptr):
        if not ptr:
            return None
        n = cf.CFStringGetLength(ptr)
        if n <= 0:
            return ""
        buf = ctypes.create_string_buffer(n * 4 + 1)
        if cf.CFStringGetCString(ptr, buf, len(buf), UTF8):
            return buf.value.decode("utf-8", "replace")
        return None

    def cf_dict(d):
        if not d:
            return None
        count = cf.CFDictionaryGetCount(d)
        if count <= 0:
            return None
        keys = (c_void_p * count)()
        vals = (c_void_p * count)()
        cf.CFDictionaryGetKeysAndValues(d, keys, vals)
        out = {}
        for i in range(count):
            k = cf_str(keys[i])
            v = vals[i]
            if not k or not v:
                continue
            tid = cf.CFGetTypeID(v)
            if tid == STRING_TID:
                out[k] = cf_str(v)
            elif tid == NUMBER_TID:
                num = c_double()
                if cf.CFNumberGetValue(v, CF_FLOAT64, byref(num)):
                    out[k] = num.value
            elif tid == DATE_TID:
                out[k] = cf.CFDateGetAbsoluteTime(v) + CF_EPOCH_OFFSET
            elif tid == BOOL_TID:
                out[k] = bool(cf.CFBooleanGetValue(v))
        return out or None

    emit_lock = threading.Lock()
    state_lock = threading.Lock()
    state = {"busy": False, "dirty": False, "info": None, "gen": 0, "timer": None}

    def write_payload(info, bundle_id):
        payload = {"info": info if info else None}
        if bundle_id:
            payload["bundleID"] = bundle_id
        line = json.dumps(payload) + "\\n"
        with emit_lock:
            sys.stdout.write(line)
            sys.stdout.flush()

    def clear_timer():
        timer = state.get("timer")
        if timer is not None:
            timer.cancel()
            state["timer"] = None

    def arm_stall_guard(gen):
        clear_timer()
        def on_timeout():
            with state_lock:
                if state["gen"] != gen or not state["busy"]:
                    return
                info = state["info"]
                state["info"] = None
                again = state["dirty"]
                state["dirty"] = False
                state["busy"] = again
                state["timer"] = None
                next_gen = state["gen"] + 1 if again else state["gen"]
                if again:
                    state["gen"] = next_gen
            write_payload(info, None)
            if again:
                with state_lock:
                    arm_stall_guard(next_gen)
                mr.MRMediaRemoteGetNowPlayingInfo(Q, byref(INFO_BLK))
        timer = threading.Timer(FETCH_STALL_RESET_SEC, on_timeout)
        timer.daemon = True
        state["timer"] = timer
        timer.start()

    def finish(bundle_id):
        with state_lock:
            clear_timer()
            info = state["info"]
            state["info"] = None
            again = state["dirty"]
            state["dirty"] = False
            state["busy"] = again
            next_gen = state["gen"] + 1 if again else state["gen"]
            if again:
                state["gen"] = next_gen
        write_payload(info, bundle_id)
        if again:
            with state_lock:
                arm_stall_guard(next_gen)
            mr.MRMediaRemoteGetNowPlayingInfo(Q, byref(INFO_BLK))

    def on_client(_b, client_ptr):
        bid = None
        if client_ptr:
            cls = libobjc.object_getClass(client_ptr)
            if cls and libobjc.class_respondsToSelector(cls, SEL_BUNDLE_ID):
                bid = cf_str(libobjc.objc_msgSend(client_ptr, SEL_BUNDLE_ID))
        finish(bid)

    def on_info(_b, info_ptr):
        info = cf_dict(info_ptr)
        with state_lock:
            state["info"] = info
        mr.MRMediaRemoteGetNowPlayingClient(Q, byref(CLIENT_BLK))

    CLIENT_CB = BLOCK_FN(on_client)
    INFO_CB = BLOCK_FN(on_info)
    CLIENT_BLK = Block(ctypes.addressof(_NSConcreteGlobalBlock), BLOCK_IS_GLOBAL, 0, CLIENT_CB, ctypes.pointer(DESC))
    INFO_BLK = Block(ctypes.addressof(_NSConcreteGlobalBlock), BLOCK_IS_GLOBAL, 0, INFO_CB, ctypes.pointer(DESC))

    def fetch():
        with state_lock:
            if state["busy"]:
                state["dirty"] = True
                return
            state["busy"] = True
            state["gen"] += 1
            gen = state["gen"]
            arm_stall_guard(gen)
        mr.MRMediaRemoteGetNowPlayingInfo(Q, byref(INFO_BLK))

    NOTIF_CB_TYPE = CFUNCTYPE(None, c_void_p, c_void_p, c_void_p, c_void_p, c_void_p)
    def on_notif(_center, _obs, _name, _obj, _info):
        fetch()
    NOTIF_CB = NOTIF_CB_TYPE(on_notif)

    mr.MRMediaRemoteRegisterForNowPlayingNotifications(Q)
    notif_name = cf.CFStringCreateWithCString(None, b"kMRMediaRemoteNowPlayingInfoDidChangeNotification", UTF8)
    cf.CFNotificationCenterAddObserver(cf.CFNotificationCenterGetLocalCenter(), None, NOTIF_CB, notif_name, None, CF_NOTIF_DELIVER_IMMEDIATELY)

    def stdin_loop():
        cmds = {"play": 0, "pause": 1, "next": 4, "prev": 5}
        for raw_line in sys.stdin:
            cmd = raw_line.strip()
            if cmd == "fetch":
                fetch()
                continue
            code = cmds.get(cmd)
            if code is not None:
                mr.MRMediaRemoteSendCommand(code, None)
                threading.Timer(CMD_REFETCH_DELAY_SEC, fetch).start()
        os._exit(0)

    threading.Thread(target=stdin_loop, daemon=True).start()
    fetch()
    cf.CFRunLoopRun()
    """
}
