import CoreMedia
import CoreVideo
import Foundation
import Network
import VideoToolbox

extension ScrcpyStreamEngine {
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
    static func targetImeValue(singleApp: Bool) -> String {
        singleApp ? "1" : "0"
    }

    final class ConnState {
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
        let launch = StreamLaunchConfig(
            run: run, priorCleanup: priorCleanup, jar: jar, adb: adb,
            serial: serial, version: version, abstractName: abstractName,
            micAbstract: micAbstract, voipAbstract: voipAbstract,
            lowPower: lowPower, micForwarding: micForwarding,
            singleAppPackage: singleAppPackage, audioOnly: audioOnly
        )
        Task { [weak self] in
            guard let self else { return }
            await self.launchStream(launch)
        }
    }

    private struct StreamLaunchConfig {
        let run: Int
        let priorCleanup: Task<Void, Never>?
        let jar: String
        let adb: any AdbRunning
        let serial: String
        let version: String
        let abstractName: String
        let micAbstract: String
        let voipAbstract: String
        let lowPower: Bool
        let micForwarding: Bool
        let singleAppPackage: String?
        let audioOnly: Bool
    }

    private func launchStream(_ config: StreamLaunchConfig) async {
        do {
            // A restart must not race the previous run's cleanup
            // (removeReverse/pkill) into killing this run.
            await config.priorCleanup?.value
            guard isCurrent(config.run) else { return }
            if !(await Self.remoteJarIsCurrent(jar: config.jar, adb: config.adb, serial: config.serial)) {
                _ = try await config.adb.push(local: config.jar, remote: Self.remoteJar, serial: config.serial)
            }
            guard isCurrent(config.run) else { return }
            let port = try await listen()
            guard isCurrent(config.run) else { return }
            _ = try await config.adb.reverse(
                remote: config.abstractName, localPort: Int(port), serial: config.serial)
            guard isCurrent(config.run) else { return }
            let (micReady, voipReady) = await prepareAudioForwarding(
                run: config.run, serial: config.serial, micAbstract: config.micAbstract,
                voipAbstract: config.voipAbstract, micForwarding: config.micForwarding,
                audioOnly: config.audioOnly
            )
            let command = Self.serverCommand(
                version: config.version,
                scidHex: String(format: "%08x", scid),
                bitRate: config.lowPower ? 3_000_000 : 5_000_000,
                maxFps: config.lowPower ? 30 : 60,
                singleApp: config.singleAppPackage != nil,
                destroyContentOnClose: destroyContentOnClose,
                audioOnly: config.audioOnly)
            _ = try await config.adb.shell([command], serial: config.serial)
            await startAudioHelperProcesses(
                run: config.run, serial: config.serial, micAbstract: config.micAbstract,
                voipAbstract: config.voipAbstract,
                flags: (micReady, voipReady, config.micForwarding, config.audioOnly)
            )
            await applyAttachImePolicy(
                run: config.run, serial: config.serial, singleAppPackage: config.singleAppPackage,
                audioOnly: config.audioOnly
            )
            // Server launched: 10s to first video (or audio-only) packet from here.
            // Pre-launch hangs are bounded by the adb timeouts above instead.
            guard isCurrent(config.run) else { return }
            armWatchdog(run: config.run)
        } catch {
            finish(run: config.run, message: "Mirror stream failed: \(error.localizedDescription)")
        }
    }



    private func prepareAudioForwarding(
        run: Int,
        serial: String,
        micAbstract: String,
        voipAbstract: String,
        micForwarding: Bool,
        audioOnly: Bool
    ) async -> (micReady: Bool, voipReady: Bool) {
        var micReady = false
        var voipReady = false
        if micForwarding, !audioOnly {
            do {
                let micPort = try await self.listenMic(run: run)
                guard self.isCurrent(run) else { return (false, false) }
                _ = try await adb.reverse(
                    remote: micAbstract, localPort: Int(micPort), serial: serial)
                guard self.isCurrent(run) else { return (false, false) }
                micReady = true
            } catch {
                PersistentLogStore.shared.log(
                    "mirror · mic setup failed: \(error.localizedDescription)")
            }
            do {
                let voipPort = try await self.listenVoip(run: run)
                guard self.isCurrent(run) else { return (micReady, false) }
                _ = try await adb.reverse(
                    remote: voipAbstract, localPort: Int(voipPort), serial: serial)
                guard self.isCurrent(run) else { return (micReady, false) }
                voipReady = true
                self.stateLock.lock()
                self.voipForwardingEnabled = true
                self.stateLock.unlock()
            } catch {
                PersistentLogStore.shared.log(
                    "mirror · VoIP audio setup failed: \(error.localizedDescription)")
            }
        }
        return (micReady, voipReady)
    }

    private func startAudioHelperProcesses(
        run: Int,
        serial: String,
        micAbstract: String,
        voipAbstract: String,
        flags: (micReady: Bool, voipReady: Bool, micForwarding: Bool, audioOnly: Bool)
    ) async {
        if flags.micForwarding, !flags.audioOnly, flags.micReady {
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
        if flags.micForwarding, !flags.audioOnly, flags.voipReady {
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
    }

    private func applyAttachImePolicy(
        run: Int,
        serial: String,
        singleAppPackage: String?,
        audioOnly: Bool
    ) async {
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
    }

}
