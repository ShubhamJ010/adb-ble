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
    static let remoteJar = "/data/local/tmp/scrcpy-server.jar"
    static let remoteLog = "/data/local/tmp/scrcpy.log"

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
    static let imeRestoreKey = "mirror.pendingImeRestore"

    let adb: AdbRunning
    let defaults: UserDefaults
    let queue = DispatchQueue(label: "adbble.mirror-stream", qos: .userInitiated)

    let stateLock = NSLock()
    var generation = 0
    var exitReported = false

    var onExit: ((String?) -> Void)?
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onVideoSize: ((CGSize) -> Void)?
    var onAudio: ((Data) -> Void)?
    var onAudioConfig: ((Data) -> Void)?
    var onClipboard: ((String) -> Void)?
    var onMicStateChange: ((Bool) -> Void)?
    var onMicLevel: ((Double) -> Void)?
    var onVoipAudio: ((Data) -> Void)?
    var serial = ""
    var scid: UInt32 = 0
    /// Package to launch on a new virtual display; nil = full-display mirror.
    var singleAppPackage: String?
    /// Single-app close behavior: true destroys the app task, false returns it
    /// to the phone's main display.
    var destroyContentOnClose = true
    /// Full-display mirror attaches UHID for the whole run. Single-app mirror
    /// attaches lazily on the first keystroke and detaches on blur/pocket so
    /// no hardware keyboard lingers while the mirror is not being typed into.
    var uhidAttached = false

    /// Full-display mirror sets `show_ime_with_hard_keyboard=0` (Mac keys are
    /// the keyboard); single-app mirror sets `1` so the phone's soft keyboard
    /// remains available while the mirror's hardware keyboard is attached.
    var listener: NWListener?
    /// One parser per socket: video/audio/control connections must never
    /// interleave bytes into a shared framing state.
    var connections: [ConnState] = []
    /// The third socket: input goes out, clipboard device messages come
    /// back. The server accepts video, audio, control in that order, so
    /// it is the third connection (marked control by accept order).
    var controlConnection: NWConnection?
    var controlWaiters: [CheckedContinuation<Void, Never>] = []
    /// Optional Mac-mic -> phone tunnel: a second listener and reverse pair,
    /// separate from the 3 scrcpy sockets so accept order stays intact.
    var micListener: NWListener?
    var micConnection: NWConnection?
    var micCapture: MirrorMicCapture?
    var micPendingSends = 0
    var micForwardingEnabled = false
    static let maxPendingMicFrames = 6
    /// Optional VoIP downlink tunnel (phone call audio -> Mac), same gate as
    /// mic forwarding: a third listener/reverse pair, framed PCM in.
    var voipListener: NWListener?
    var voipConnection: NWConnection?
    var voipBuffer = Data()
    var voipForwardingEnabled = false
    var audioOnly = false
    static let maxVoipFrameBytes = 1 << 20
    static let maxVoipBufferedBytes = 1 << 19
    /// True when this run changed `show_ime_with_hard_keyboard` and should
    /// restore it on exit (the prior value itself is persisted in `defaults`
    /// so a crash, ADB drop, or quick quit still heals on next connect).
    var changedImeSetting = false
    /// Decoded video pixel size from the H.264 format description. The
    /// server drops positional input whose screen size differs from it.
    var videoSize: CGSize?

    /// Per-socket classification state. The server opens video, audio and
    /// control sockets that accept in connection order, but we classify
    /// by the bytes each socket actually sends (audio starts with its
    /// 4-byte codec id, video with the 80-byte device handshake) instead
    /// of trusting order. The control socket is the exception: marked by
    /// accept order, its device messages are never read as media.
    static let rawAudioCodecId: UInt32 = 0x0072_6177
    static let aacAudioCodecId: UInt32 = 0x0061_6163
    static let h265CodecId: UInt32 = 0x6832_3635
    static let otherAudioCodecIds: [UInt32] = [0x6F70_7573, 0x666C_6163]

    /// Decide a socket's kind from its first bytes; nil = not enough yet.
    var videoCodec: VideoCodec = .h264
    var format: CMVideoFormatDescription?
    var session: VTDecompressionSession?

    /// Serializes phone cleanup across restarts: a new run awaits the
    /// previous run's cleanup instead of racing it.
    var cleanupTask: Task<Void, Never>?
    /// Startup watchdog (queue-confined): 10s to first video packet, then off.
    var watchdogItem: DispatchWorkItem?
    var lastPacketAt: TimeInterval = 0
    var sawPacket = false
    var didTurnDisplayOff = false
    var startScreenOff = true

    init(adb: AdbRunning, defaults: UserDefaults = .standard) {
        self.adb = adb
        self.defaults = defaults
    }

    static let startupTimeout: TimeInterval = 10

    /// Startup-only deadline. Once a video packet has arrived the stream
    /// is live, and packet silence is normal: scrcpy-server captures
    /// nothing while the phone screen is static, so a live idle limit
    /// kills a healthy mirror seconds after it starts. A dead socket
    /// still ends the run via the connection handlers — silence alone
    /// never does. Audio packets never count (see `touchPacket` call site).
}
