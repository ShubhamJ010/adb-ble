import CoreMedia
import CoreVideo
import Foundation
import Network
import VideoToolbox

/// Runs the scrcpy server ourselves and decodes its H.264 stream in-window:
/// push the server jar, reverse-tunnel a local listener to the phone, launch
/// the server with the client's exact arguments, parse the video socket and
/// feed VideoToolbox. No scrcpy window appears; input rides the
/// control socket, which also carries native clipboard device messages.
///
/// The wire format was verified against scrcpy-server 5.0.1 on a real
/// device (see `ScrcpyStreamParser`). The process engine remains the
/// fallback when this engine cannot start.
final class ScrcpyStreamEngine {
    enum StreamError: LocalizedError, Equatable {
        case missingServerJar
        case unsupportedVersion(String)
        case invalidPackage
        case micUnavailable
        case voipUnavailable

        var errorDescription: String? {
            switch self {
            case .missingServerJar:
                "scrcpy-server not found next to the scrcpy install"
            case .unsupportedVersion(let version):
                "scrcpy \(version.isEmpty ? "unknown" : version) is not supported — mirror needs scrcpy 5.x"
            case .invalidPackage:
                "The foreground app package is not valid for single-app mirror"
            case .micUnavailable:
                "microphone channel could not open"
            case .voipUnavailable:
                "VoIP audio channel could not open"
            }
        }
    }

    private static let remoteJar = "/data/local/tmp/scrcpy-server.jar"
    private static let remoteLog = "/data/local/tmp/scrcpy.log"

    /// Server launch command. One place so full-display and single-app
    /// variants stay pure and testable. Single-app adds a new virtual
    /// display with no system decorations and no stay-awake wake lock, so
    /// the physical phone sleeps/uses its keyboard as always.
    /// `destroyContentOnClose` (default true) closes the app when the
    /// virtual display is destroyed; false moves its task back to the
    /// main display.
    /// Both full-display and single-app use `audio_source=playback` (loopback
    /// only, no audio_dup): default `output` (REMOTE_SUBMIX) leaks virtual-display
    /// and AAudio/USAGE_GAME audio to the phone speaker on Android 14. Playback
    /// capture sends phone playback to the Mac and keeps the phone silent.
    /// Needs Android 13+; on older Android scrcpy disables audio and video continues.
    static func serverCommand(
        version: String,
        scidHex: String,
        bitRate: Int,
        maxFps: Int,
        singleApp: Bool,
        destroyContentOnClose: Bool = true,
        audioOnly: Bool = false
    ) -> String {
        if audioOnly {
            return """
            CLASSPATH=\(remoteJar) app_process / com.genymobile.scrcpy.Server \(version) \
            scid=\(scidHex) log_level=info \
            video=false audio=true audio_codec=aac audio_source=playback \
            control=false stay_awake=false send_dummy_byte=false send_device_meta=false \
            > \(remoteLog) 2>&1 & echo started
            """
        }
        let base = """
        CLASSPATH=\(remoteJar) app_process / com.genymobile.scrcpy.Server \(version) \
        scid=\(scidHex) log_level=info \
        video_codec=h265 video_bit_rate=\(bitRate) \
        audio=true audio_codec=aac audio_source=playback control=true \
        max_size=1080 max_fps=\(maxFps) stay_awake=\(singleApp ? "false" : "true") \
        clipboard_autosync=true
        """
        let displayArgs = singleApp
            ? " new_display= vd_system_decorations=false vd_destroy_content=\(destroyContentOnClose ? "true" : "false")"
            : ""
        return "\(base)\(displayArgs) > \(remoteLog) 2>&1 & echo started"
    }
    static let imeRestoreKey = "mirror.pendingImeRestore"

    private let adb: AdbRunning
    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "adbble.mirror-stream", qos: .userInitiated)

    private let stateLock = NSLock()
    private var generation = 0
    private var exitReported = false

    private var onExit: ((String?) -> Void)?
    private var onFrame: ((CVPixelBuffer) -> Void)?
    private var onVideoSize: ((CGSize) -> Void)?
    private var onAudio: ((Data) -> Void)?
    private var onAudioConfig: ((Data) -> Void)?
    private var onClipboard: ((String) -> Void)?
    private var onMicStateChange: ((Bool) -> Void)?
    private var onMicLevel: ((Double) -> Void)?
    private var onVoipAudio: ((Data) -> Void)?
    private var serial = ""
    private var scid: UInt32 = 0
    /// Package to launch on a new virtual display; nil = full-display mirror.
    private var singleAppPackage: String?
    /// Single-app close behavior: true destroys the app task, false returns it
    /// to the phone's main display.
    private var destroyContentOnClose = true
    /// Full-display mirror attaches UHID for the whole run. Single-app mirror
    /// attaches lazily on the first keystroke and detaches on blur/pocket so
    /// no hardware keyboard lingers while the mirror is not being typed into.
    private var uhidAttached = false

    /// Full-display mirror sets `show_ime_with_hard_keyboard=0` (Mac keys are
    /// the keyboard); single-app mirror sets `1` so the phone's soft keyboard
    /// remains available while the mirror's hardware keyboard is attached.
    static func targetImeValue(singleApp: Bool) -> String {
        singleApp ? "1" : "0"
    }

    private var listener: NWListener?
    /// One parser per socket: video/audio/control connections must never
    /// interleave bytes into a shared framing state.
    private var connections: [ConnState] = []
    /// The third socket: input goes out, clipboard device messages come
    /// back. The server accepts video, audio, control in that order, so
    /// it is the third connection (marked control by accept order).
    private var controlConnection: NWConnection?
    private var controlWaiters: [CheckedContinuation<Void, Never>] = []
    /// Optional Mac-mic -> phone tunnel: a second listener and reverse pair,
    /// separate from the 3 scrcpy sockets so accept order stays intact.
    private var micListener: NWListener?
    private var micConnection: NWConnection?
    private var micCapture: MirrorMicCapture?
    private var micPendingSends = 0
    private var micForwardingEnabled = false
    private static let maxPendingMicFrames = 6
    /// Optional VoIP downlink tunnel (phone call audio -> Mac), same gate as
    /// mic forwarding: a third listener/reverse pair, framed PCM in.
    private var voipListener: NWListener?
    private var voipConnection: NWConnection?
    private var voipBuffer = Data()
    private var voipForwardingEnabled = false
    private var audioOnly = false
    private static let maxVoipFrameBytes = 1 << 20
    private static let maxVoipBufferedBytes = 1 << 19
    /// True when this run changed `show_ime_with_hard_keyboard` and should
    /// restore it on exit (the prior value itself is persisted in `defaults`
    /// so a crash, ADB drop, or quick quit still heals on next connect).
    private var changedImeSetting = false
    /// Decoded video pixel size from the H.264 format description. The
    /// server drops positional input whose screen size differs from it.
    private var videoSize: CGSize?

    /// Per-socket classification state. The server opens video, audio and
    /// control sockets that accept in connection order, but we classify
    /// by the bytes each socket actually sends (audio starts with its
    /// 4-byte codec id, video with the 80-byte device handshake) instead
    /// of trusting order. The control socket is the exception: marked by
    /// accept order, its device messages are never read as media.
    private final class ConnState {
        let connection: NWConnection
        var kind: SocketKind = .unclassified
        var parser: ScrcpyStreamParser?
        var deviceParser = ScrcpyDeviceMessageParser()
        var pending = Data()
        var videoCodec: VideoCodec = .h264
        var audioCodecId: UInt32 = rawAudioCodecId

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    enum VideoCodec: Equatable {
        case h264
        case h265
    }

    enum SocketKind {
        case video
        case audio
        /// Audio socket speaking a codec we did not ask for: drain
        /// silently so video is unaffected.
        case discard
        /// Third socket by accept order: device messages (clipboard).
        case control
        case unclassified
    }

    static let rawAudioCodecId: UInt32 = 0x0072_6177
    static let aacAudioCodecId: UInt32 = 0x0061_6163
    private static let h265CodecId: UInt32 = 0x6832_3635
    private static let otherAudioCodecIds: [UInt32] = [0x6F70_7573, 0x666C_6163]

    /// Decide a socket's kind from its first bytes; nil = not enough yet.
    static func classifySocket(firstBytes: Data) -> SocketKind? {
        if firstBytes.count >= 4 {
            let id = firstBytes.withUnsafeBytes {
                UInt32(bigEndian: $0.load(as: UInt32.self))
            }
            if id == rawAudioCodecId || id == aacAudioCodecId { return .audio }
            if otherAudioCodecIds.contains(id) { return .discard }
        }
        if firstBytes.count >= ScrcpyStreamParser.videoHandshakeLength {
            return .video
        }
        return nil
    }

    /// Reads the 4-byte codec tag at offset 64 of the 80-byte video handshake.
    static func detectVideoCodec(handshake: Data) -> VideoCodec {
        guard handshake.count >= 68 else { return .h264 }
        let id = handshake.subdata(in: 64..<68).withUnsafeBytes {
            UInt32(bigEndian: $0.load(as: UInt32.self))
        }
        return id == h265CodecId ? .h265 : .h264
    }

    private var videoCodec: VideoCodec = .h264
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    /// Serializes phone cleanup across restarts: a new run awaits the
    /// previous run's cleanup instead of racing it.
    private var cleanupTask: Task<Void, Never>?
    /// Startup watchdog (queue-confined): 10s to first video packet, then off.
    private var watchdogItem: DispatchWorkItem?
    private var lastPacketAt: TimeInterval = 0
    private var sawPacket = false
    private var didTurnDisplayOff = false
    private var startScreenOff = true

    init(adb: AdbRunning, defaults: UserDefaults = .standard) {
        self.adb = adb
        self.defaults = defaults
    }

    static func restoreIme(
        prior: String,
        adb: AdbRunning,
        serial: String,
        defaults: UserDefaults = .standard
    ) async {
        let cmd = prior == "null"
            ? "settings delete secure show_ime_with_hard_keyboard"
            : "settings put secure show_ime_with_hard_keyboard \(prior)"
        do {
            _ = try await adb.shell([cmd], serial: serial)
            if defaults.string(forKey: imeRestoreKey) == prior {
                defaults.removeObject(forKey: imeRestoreKey)
            }
        } catch {
            // Leave imeRestoreKey set so the next ADB connect retries.
        }
    }

    static func restorePendingIme(
        adb: AdbRunning,
        serial: String,
        defaults: UserDefaults = .standard
    ) async {
        guard let prev = defaults.string(forKey: imeRestoreKey), !prev.isEmpty else { return }
        await restoreIme(prior: prev, adb: adb, serial: serial, defaults: defaults)
    }

    func start(
        install: ScrcpyInstall,
        serial: String,
        lowPower: Bool = false,
        screenOff: Bool = true,
        micForwarding: Bool = false,
        singleAppPackage: String? = nil,
        destroyContentOnClose: Bool = true,
        audioOnly: Bool = false,
        onExit: @escaping (String?) -> Void,
        onFrame: @escaping (CVPixelBuffer) -> Void,
        onVideoSize: @escaping (CGSize) -> Void = { _ in },
        onAudio: @escaping (Data) -> Void = { _ in },
        onAudioConfig: @escaping (Data) -> Void = { _ in },
        onClipboard: @escaping (String) -> Void = { _ in },
        onMicStateChange: @escaping (Bool) -> Void = { _ in },
        onMicLevel: @escaping (Double) -> Void = { _ in },
        onVoipAudio: @escaping (Data) -> Void = { _ in }
    ) throws {
        guard install.isSupportedVersion else {
            throw StreamError.unsupportedVersion(install.version)
        }
        if let singleAppPackage, !MirrorTarget.isValidPackageName(singleAppPackage) {
            throw StreamError.invalidPackage
        }
        guard let jar = install.serverJarPath else { throw StreamError.missingServerJar }
        stop()
        self.onExit = onExit
        self.onFrame = onFrame
        self.onVideoSize = onVideoSize
        self.onAudio = onAudio
        self.onAudioConfig = onAudioConfig
        self.onClipboard = onClipboard
        self.onMicStateChange = onMicStateChange
        self.onMicLevel = onMicLevel
        self.onVoipAudio = onVoipAudio
        self.serial = serial
        self.singleAppPackage = singleAppPackage
        self.destroyContentOnClose = destroyContentOnClose
        // The server parses scid as a signed Java int: keep it positive.
        scid = UInt32.random(in: 1...0x7FFF_FFFF)
        let micAbstract = String(format: "adbble_mic_%08x", scid)
        let voipAbstract = String(format: "adbble_voip_%08x", scid)
        stateLock.lock()
        generation &+= 1
        exitReported = false
        didTurnDisplayOff = false
        self.audioOnly = audioOnly
        startScreenOff = !audioOnly && screenOff && singleAppPackage == nil
        micForwardingEnabled = !audioOnly && micForwarding
        voipForwardingEnabled = false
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
                var micReady = false
                var voipReady = false
                if micForwarding, !audioOnly {
                    do {
                        let micPort = try await self.listenMic(run: run)
                        guard self.isCurrent(run) else { return }
                        _ = try await adb.reverse(
                            remote: micAbstract, localPort: Int(micPort), serial: serial)
                        guard self.isCurrent(run) else { return }
                        micReady = true
                    } catch {
                        PersistentLogStore.shared.log(
                            "mirror · mic setup failed: \(error.localizedDescription)")
                    }
                    do {
                        let voipPort = try await self.listenVoip(run: run)
                        guard self.isCurrent(run) else { return }
                        _ = try await adb.reverse(
                            remote: voipAbstract, localPort: Int(voipPort), serial: serial)
                        guard self.isCurrent(run) else { return }
                        voipReady = true
                        self.stateLock.lock()
                        self.voipForwardingEnabled = true
                        self.stateLock.unlock()
                    } catch {
                        PersistentLogStore.shared.log(
                            "mirror · VoIP audio setup failed: \(error.localizedDescription)")
                    }
                }
                let bitRate = lowPower ? 3_000_000 : 5_000_000
                let maxFps = lowPower ? 30 : 60
                let command = Self.serverCommand(
                    version: version,
                    scidHex: String(format: "%08x", self.scid),
                    bitRate: bitRate,
                    maxFps: maxFps,
                    singleApp: singleAppPackage != nil,
                    destroyContentOnClose: self.destroyContentOnClose,
                    audioOnly: audioOnly)
                _ = try await adb.shell([command], serial: serial)
                if micForwarding, !audioOnly, micReady {
                    // Keep pkill in its own shell call: if chained with the launch
                    // command, `[a]dbble_mic_` matches `adbble_mic_<scid>` in the
                    // shell's own command line and kills itself (exit 143).
                    _ = try? await adb.shell(["pkill -f '[a]dbble_mic_' || true"], serial: serial)
                    guard self.isCurrent(run) else { return }
                    let micCommand = """
                    APK=$(pm path \(SetupConfig.package) | head -n 1 | cut -d: -f2); \
                    if [ -z "$APK" ]; then echo "AdbBle APK not installed" > /data/local/tmp/adbble-mic.log; \
                    else (CLASSPATH="$APK" app_process / in.sj010.adbble.mirror.MicInjector \(micAbstract) \
                    > /data/local/tmp/adbble-mic.log 2>&1) & fi; echo started
                    """
                    _ = try? await adb.shell([micCommand], serial: serial)
                }
                if micForwarding, !audioOnly, voipReady {
                    _ = try? await adb.shell(["pkill -f '[a]dbble_voip_' || true"], serial: serial)
                    guard self.isCurrent(run) else { return }
                    let voipCommand = """
                    APK=$(pm path \(SetupConfig.package) | head -n 1 | cut -d: -f2); \
                    if [ -z "$APK" ]; then echo "AdbBle APK not installed" > /data/local/tmp/adbble-voip.log; \
                    else (CLASSPATH="$APK" app_process / in.sj010.adbble.mirror.VoipAudioSink \(voipAbstract) \
                    > /data/local/tmp/adbble-voip.log 2>&1) & fi; echo started
                    """
                    _ = try? await adb.shell([voipCommand], serial: serial)
                }
                // Attach-time IME policy: full-display hides the soft keyboard
                // (Mac keys own input); single-app sets `1` so the phone's soft
                // keyboard stays available with the mirror's hardware keyboard.
                // Only override when the prior value is known and restore it on exit.
                guard self.isCurrent(run) else { return }
                if !audioOnly {
                    if self.defaults.string(forKey: Self.imeRestoreKey) == nil,
                       let current = try? await adb.shell(
                        ["settings get secure show_ime_with_hard_keyboard"], serial: serial) {
                        guard self.isCurrent(run) else { return }
                        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            self.defaults.set(trimmed, forKey: Self.imeRestoreKey)
                        }
                    }
                    if let prior = self.defaults.string(forKey: Self.imeRestoreKey), !prior.isEmpty {
                        guard self.isCurrent(run) else { return }
                        let imeValue = Self.targetImeValue(singleApp: singleAppPackage != nil)
                        let applied = (try? await adb.shell(
                            ["settings put secure show_ime_with_hard_keyboard \(imeValue)"],
                            serial: serial)) != nil
                        if applied {
                            self.stateLock.lock()
                            let stillCurrent = self.generation == run
                            if stillCurrent { self.changedImeSetting = true }
                            self.stateLock.unlock()
                            guard stillCurrent else {
                                await Self.restoreIme(
                                    prior: prior, adb: adb, serial: serial, defaults: self.defaults)
                                return
                            }
                        }
                    }
                    guard self.isCurrent(run) else { return }
                    if singleAppPackage == nil {
                        await self.dismissSoftKeyboardIfShown(run: run)
                    }
                }
                // Server launched: 10s to first video (or audio-only) packet from here.
                // Pre-launch hangs are bounded by the adb timeouts above instead.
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

    /// Startup-only deadline. Once a video packet has arrived the stream
    /// is live, and packet silence is normal: scrcpy-server captures
    /// nothing while the phone screen is static, so a live idle limit
    /// kills a healthy mirror seconds after it starts. A dead socket
    /// still ends the run via the connection handlers — silence alone
    /// never does. Audio packets never count (see `touchPacket` call site).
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

    private func cleanUpRemote(wakeFallback: Bool = false) {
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

    private static func makeLowLatencyParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: nil, tcp: tcp)
    }

    private func listen() async throws -> UInt16 {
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
    private func listenMic(run: Int) async throws -> UInt16 {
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

    private func acceptMic(_ connection: NWConnection, run: Int) {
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
    private func receiveMicControl(_ connection: NWConnection, run: Int) {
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

    private func setMicDemand(active: Bool, run: Int) {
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
    private func sendMicPCM(_ pcm: Data, run: Int) {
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
    private func stopMicChannel(run: Int) {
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
    private func listenVoip(run: Int) async throws -> UInt16 {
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

    private func acceptVoip(_ connection: NWConnection, run: Int) {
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
    private func receiveVoip(_ connection: NWConnection, run: Int) {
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
    private func stopVoipChannel(run: Int) {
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

    private func currentGeneration() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation
    }

    private func currentIsAudioOnly() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return audioOnly
    }

    private func accept(_ connection: NWConnection) {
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
        if state.kind == .control {
            let handler = onClipboard
            for text in state.deviceParser.feed(data) {
                DispatchQueue.main.async { handler?(text) }
            }
            return
        }
        if state.parser == nil {
            state.pending.append(data)
            guard let kind = Self.classifySocket(firstBytes: state.pending) else { return }
            switch kind {
            case .video:
                state.kind = .video
                let codec = Self.detectVideoCodec(handshake: state.pending)
                state.videoCodec = codec
                videoCodec = codec
                state.parser = ScrcpyStreamParser(handshakeLength: ScrcpyStreamParser.videoHandshakeLength)
            case .audio:
                state.kind = .audio
                if state.pending.count >= 4 {
                    state.audioCodecId = state.pending.withUnsafeBytes {
                        UInt32(bigEndian: $0.load(as: UInt32.self))
                    }
                }
                state.parser = ScrcpyStreamParser(handshakeLength: ScrcpyStreamParser.audioHandshakeLength)
            case .discard:
                state.kind = .discard
                state.parser = ScrcpyStreamParser(handshakeLength: ScrcpyStreamParser.audioHandshakeLength)
            case .control, .unclassified:
                break // control handled above; classify never returns unclassified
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
        // Startup proof is a video packet (or audio packet in audio-only mode).
        if (state.kind == .video || (currentIsAudioOnly() && state.kind == .audio)), !packets.isEmpty { touchPacket() }
        switch state.kind {
        case .video:
            for packet in packets { handle(packet, run: run) }
        case .audio:
            let onAudio = onAudio
            let onAudioConfig = onAudioConfig
            for packet in packets {
                switch packet {
                case .session:
                    break // session packets are video-only; audio ignores
                case .config(let payload):
                    if state.audioCodecId == Self.aacAudioCodecId {
                        onAudioConfig?(payload)
                    }
                case .media(let payload, _, _):
                    onAudio?(payload)
                }
            }
        case .discard, .control, .unclassified:
            break
        }
    }

    // MARK: - Decoding

    private func handle(_ packet: ScrcpyPacket, run: Int) {
        switch packet {
        case .session(let width, let height):
            // New size announced ahead of the config + first frame:
            // surface it now so the panel blur/resize transition starts
            // during the encoder-restart gap, not after it.
            let size = CGSize(width: width, height: height)
            stateLock.lock()
            videoSize = size
            let handler = onVideoSize
            stateLock.unlock()
            DispatchQueue.main.async { handler?(size) }
        case .config(let annexB):
            makeSession(config: annexB, run: run)
        case .media(let annexB, let ptsUs, _):
            decode(annexB, ptsUs: ptsUs, run: run)
        }
    }

    private func makeSession(config: Data, run: Int) {
        guard isCurrent(run),
              let sessionPair = Self.makeFormatAndSession(config: config, codec: videoCodec) else {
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
        let dimensions = CMVideoFormatDescriptionGetDimensions(sessionPair.format)
        stateLock.lock()
        videoSize = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
        stateLock.unlock()
    }

    /// Mac -> phone clipboard (native ⌘V paste sends paste=true so the
    /// server also presses KEYCODE_PASTE after setting the clip).
    func sendClipboard(text: String, paste: Bool) {
        sendControl(ScrcpyControlMessage.setClipboard(text: text, paste: paste))
    }

    /// Detaches the UHID keyboard in single-app mode so Android sees no
    /// hardware keyboard when the user switches back to the physical phone.
    func detachSingleAppKeyboard() {
        stateLock.lock()
        guard singleAppPackage != nil, uhidAttached, let control = controlConnection else {
            stateLock.unlock()
            return
        }
        uhidAttached = false
        stateLock.unlock()
        let emptyReport = MirrorKeyboard.hidReport(modifierByte: 0, usages: [])
        control.send(
            content: ScrcpyControlMessage.uhidInput(report: emptyReport),
            completion: .contentProcessed { _ in })
        control.send(
            content: ScrcpyControlMessage.uhidDestroy(),
            completion: .contentProcessed { _ in })
    }

    /// Sends one UHID HID report (keyboard currently held keys + modifiers).
    /// In single-app mode, attaches lazily on the first actual keystroke.
    func sendHidReport(_ report: [UInt8]) {
        stateLock.lock()
        let needsAttach = singleAppPackage != nil && !uhidAttached && controlConnection != nil
        if needsAttach { uhidAttached = true }
        let control = controlConnection
        stateLock.unlock()
        if needsAttach, let control {
            control.send(
                content: ScrcpyControlMessage.uhidCreate(
                    name: "AdbBle Keyboard",
                    descriptor: MirrorKeyboard.hidReportDescriptor),
                completion: .contentProcessed { _ in })
        }
        sendControl(ScrcpyControlMessage.uhidInput(report: report))
    }

    /// Inject-keycode event. Only Android Back/Home use this: no HID usage
    /// maps to KEYCODE_BACK/HOME (usage 74 = cursor Home, not phone Home).
    func sendKey(action: UInt8, keycode: Int, repeatCount: Int, metaState: Int32) {
        sendControl(ScrcpyControlMessage.keycode(
            action: action, keycode: keycode, repeatCount: repeatCount, metaState: metaState))
    }

    /// Re-asserts or restores the phone's physical display power mode.
    /// Single-app mode never touches the physical display the user holds.
    func setDisplayPower(on: Bool) {
        stateLock.lock()
        let singleApp = singleAppPackage != nil
        stateLock.unlock()
        guard !singleApp else { return }
        sendControl(ScrcpyControlMessage.setDisplayPower(on: on))
    }

    /// Temporarily restore or hide Android's soft keyboard while full-display
    /// mirror stays warm (e.g. soft-releasing the phone after 15 s pocketed).
    func setSoftKeyboardVisible(_ visible: Bool) {
        stateLock.lock()
        let allowed = singleAppPackage == nil && changedImeSetting && !serial.isEmpty
        let targetSerial = serial
        stateLock.unlock()
        guard allowed else { return }
        let adb = self.adb
        let value = visible ? "1" : "0"
        Task.detached(priority: .utility) {
            _ = try? await adb.shell(
                ["settings put secure show_ime_with_hard_keyboard \(value)"],
                serial: targetSerial)
        }
    }

    /// One-shot at run start: if the soft IME is already shown (latched
    /// before the UHID keyboard attached / setting flipped), dismiss it.
    /// Runs after the control socket connects (UHID create rides it):
    /// dismissing earlier races the attach and the IME can come back.
    /// The grep runs on-device: full dumpsys output would deadlock the
    /// adb pipe (reader drains only at exit; >64KB blocks the writer).
    /// Back with the IME shown is consumed by system policy to hide the
    /// IME — the app does not navigate back. Sent only while a check
    /// says shown (max 3 tries), so a hidden IME never gets a stray Back.
    private func waitForControlConnection(run: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            stateLock.lock()
            if generation != run || controlConnection != nil {
                stateLock.unlock()
                continuation.resume()
            } else {
                controlWaiters.append(continuation)
                stateLock.unlock()
            }
        }
        return isCurrent(run)
    }

    private func dismissSoftKeyboardIfShown(run: Int) async {
        guard await waitForControlConnection(run: run), !serial.isEmpty else { return }
        for _ in 0..<3 {
            guard isCurrent(run) else { return }
            guard let shown = try? await adb.shell(
                ["dumpsys input_method | grep -m 1 mInputShown"], serial: serial),
                  shown.contains("mInputShown=true") else { return }
            _ = try? await adb.shell(["input keyevent 4"], serial: serial) // KEYCODE_BACK
            PersistentLogStore.shared.log("mirror · soft keyboard dismissed at start")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func sendControl(_ message: Data) {
        stateLock.lock()
        let connection = controlConnection
        stateLock.unlock()
        connection?.send(content: message, completion: .contentProcessed { _ in })
    }

    /// Decoded video pixel size, nil until the first config packet. Used by
    /// the swipe replay to convert trackpad points to video pixels.
    var videoPixelSize: CGSize? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return videoSize
    }

    /// Injects one scroll event at a normalized point (0...1, top-left
    /// origin) of the video frame. Drops the event until the control socket
    /// and the video size are known — the stream is not interactive yet.
    func sendScroll(h: Double, v: Double, atUnitPoint point: CGPoint) {
        guard h != 0 || v != 0 else { return }
        sendToPhone({ width, height, x, y in
            ScrcpyControlMessage.scroll(
                hScroll: h, vScroll: v, x: x, y: y, width: width, height: height)
        }, atUnitPoint: point)
    }

    /// Injects one finger touch event (tap = down+up, drag = down, moves,
    /// up) at a normalized point of the video frame. Same channel and
    /// pixel mapping as `sendScroll`.
    func sendTouch(
        _ action: ScrcpyControlMessage.TouchAction,
        pointerId: Int64 = ScrcpyControlMessage.genericFingerPointerId,
        atUnitPoint point: CGPoint
    ) {
        let pressure = action == .up ? 0 : ScrcpyControlMessage.fullPressure
        sendToPhone({ width, height, x, y in
            ScrcpyControlMessage.touch(
                action, pointerId: pointerId, x: x, y: y,
                width: width, height: height, pressure: pressure)
        }, atUnitPoint: point)
    }

    /// One message build with the current video pixel size and control
    /// socket. Fire and forget: a broken control socket ends the run through
    /// the video socket handler; input loss alone must not kill a live mirror.
    private func sendToPhone(
        _ build: (_ width: Int, _ height: Int, _ x: Int, _ y: Int) -> Data,
        atUnitPoint point: CGPoint
    ) {
        stateLock.lock()
        let connection = controlConnection
        let size = videoSize
        stateLock.unlock()
        guard let connection, let size, size.width >= 2, size.height >= 2 else { return }
        let width = Int(size.width)
        let height = Int(size.height)
        let x = min(max(Int((point.x * size.width).rounded()), 0), width - 1)
        let y = min(max(Int((point.y * size.height).rounded()), 0), height - 1)
        connection.send(content: build(width, height, x, y), completion: .contentProcessed { _ in })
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
        config: Data,
        codec: VideoCodec = .h264
    ) -> (format: CMVideoFormatDescription, session: VTDecompressionSession)? {
        // Ranges into `config`, no per-NAL copies: parameter-set pointers
        // address straight into the original buffer during this sync call.
        let nals = annexBNALRanges(config)
        var format: CMVideoFormatDescription?
        var status: OSStatus = -1
        switch codec {
        case .h264:
            guard let sps = nals.first(where: { (config[$0.lowerBound] & 0x1F) == 7 }),
                  let pps = nals.first(where: { (config[$0.lowerBound] & 0x1F) == 8 })
            else { return nil }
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
        case .h265:
            guard let vps = nals.first(where: { ((config[$0.lowerBound] >> 1) & 0x3F) == 32 }),
                  let sps = nals.first(where: { ((config[$0.lowerBound] >> 1) & 0x3F) == 33 }),
                  let pps = nals.first(where: { ((config[$0.lowerBound] >> 1) & 0x3F) == 34 })
            else { return nil }
            config.withUnsafeBytes { raw in
                let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let pointers = [
                    base.advanced(by: vps.lowerBound),
                    base.advanced(by: sps.lowerBound),
                    base.advanced(by: pps.lowerBound),
                ]
                status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 3,
                    parameterSetPointers: pointers,
                    parameterSetSizes: [vps.count, sps.count, pps.count],
                    nalUnitHeaderLength: 4,
                    extensions: nil,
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
