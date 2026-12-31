import CoreVideo
import Darwin
import Foundation

/// Mirror window state. Main thread only, like `AppModel`: the menu bar button,
/// the window and the engine callbacks all touch it there.
///
/// The session owns one scrcpy stream engine and nothing else. It never retries
/// on its own — a failed mirror shows the reason and waits for the user —
/// because a mirror is a visible window, not a background service.
@Observable
final class MirrorSession {
    var phase: Phase = .checking
    var install: ScrcpyInstall?
    /// Latest decoded picture from the stream engine.
    var latestFrame: CVPixelBuffer?
    /// Decoded video pixel size. Flips when the device rotates: the server
    /// sends a fresh encoder config with swapped dimensions. This is the
    /// panel's resize + input-mapping truth; `deviceSize` below is only the
    /// pre-first-frame fallback (`wm size` is physical, never rotates).
    var videoSize: CGSize?
    /// True while a rotation transition (blur + panel morph) is in flight.
    var isRotating = false
    /// True when decoded frames stay pure black for >=350ms (FLAG_SECURE / PIN).
    var isBlackFrame = false
    /// Masked character count typed while locked on a black PIN/password screen.
    var lockedTypedCount = 0
    /// True only while Mac `AVAudioEngine` is running and linked to Android's active mic demand.
    var isMicActive = false
    /// Normalized 0...1 Mac mic audio level for upper-edge glow beat reactivity.
    var micLevel: Double = 0

    /// Set by the window controller on open: start as soon as scrcpy is
    /// located, so opening the window is the only user gesture needed.
    var startWhenReady = false
    /// One automatic retry after a startup timeout (flaky first-frame
    /// stall, mostly on virtual-display starts); reset on live/stop.
    @ObservationIgnored var startupRetryUsed = false
    /// Package requested for the next start; nil = full-display mirror.
    /// Snapshotted into `singleAppPackage` when the run starts, so a phone
    /// foreground change never retargets a running mirror.
    @ObservationIgnored var requestedSingleAppPackage: String?
    /// True when the active session forwards phone audio only (no video/control).
    var isAudioOnly = false
    /// Intent for the next deferred start once `scrcpy` finishes locating.
    @ObservationIgnored var requestedAudioOnly = false
    /// Package this run shows on a virtual display, nil for full mirror.
    var singleAppPackage: String?
    /// Sampled top-edge color of the active frame in single-app mode, used to
    /// bleed the app's header tint into the synthetic status bar strip.
    var topEdgeColor: MirrorTopEdgeColor?

    static let rotationDirtyKey = "mirror.forcedRotationPending"
    static let priorAutoRotateKey = "mirror.priorAutoRotate"

    @ObservationIgnored let adb: AdbRunning
    @ObservationIgnored let defaults: UserDefaults
    /// ADB serial (`ip:port`) while the transport is live, nil otherwise.
    @ObservationIgnored let serial: () -> String?
    /// True when phone battery is low and unplugged, to drop FPS/bitrate.
    @ObservationIgnored let lowPower: () -> Bool
    /// True when physical phone display should turn off while mirroring.
    @ObservationIgnored let screenOff: () -> Bool
    /// True when the Mac microphone should feed the phone mic while mirroring.
    @ObservationIgnored let micForwarding: () -> Bool
    /// True when closing a single-app mirror should close the app instead of
    /// returning it to the phone's main display.
    @ObservationIgnored let closeAppOnExit: () -> Bool
    /// Folder for `⌃⌘S` screenshots; nil falls back to macOS screenshot folder.
    @ObservationIgnored let screenshotDirectory: () -> URL
    /// True when a saved screenshot should be revealed in Finder.
    @ObservationIgnored let screenshotReveal: () -> Bool
    /// True when Android Keyguard is currently locked.
    @ObservationIgnored let isLocked: () -> Bool
    /// Native-clipboard phone -> Mac sink (AppModel applies + logs it).
    @ObservationIgnored let phoneClipboard: (String) -> Void
    /// Pushes a Mac image (⌘V / drop) to the Android clipboard before KEYCODE_PASTE.
    @ObservationIgnored let onPasteImage: (Data, String) async -> Bool
    /// Echo guards: last text sent to / received from the phone this run.
    @ObservationIgnored var mirrorClipSent = ""
    @ObservationIgnored var mirrorClipReceived = ""
    @ObservationIgnored var engine: ScrcpyStreamEngine?
    @ObservationIgnored var locateTask: Task<Void, Never>?
    /// Device display size in pixels (`wm size`), fetched by the panel
    /// controller to aspect-fit the window.
    @ObservationIgnored var deviceSize: (width: Int, height: Int)?
    /// Size the panel aspect-fits to: live video size, else `wm size`.
    @ObservationIgnored var runID = UUID()
    @ObservationIgnored var hasLocated = false
    /// Decoded frames arrive at stream rate (up to 60/s); publishing every
    /// one invalidates SwiftUI + re-renders via CIContext each time.
    /// Coalesce to display rate — dropped frames are simply never shown,
    /// the next decoded frame replaces them. Same gate transfers use.
    @ObservationIgnored let frameGate = TransferProgressGate(interval: 1.0 / 60.0)
    @ObservationIgnored let topEdgeColorGate = TransferProgressGate(interval: 0.12)
    /// Raw-PCM sink for the audio socket; silent unless packets arrive.
    @ObservationIgnored let audioPlayer = MirrorAudioPlayer()
    /// Trackpad scroll calibration (one place for gain/direction).
    @ObservationIgnored let scrollMapper = MirrorScrollMapper()
    /// In-flight two-finger swipe replay (nil between gestures).
    @ObservationIgnored var swipe: SwipeState?
    /// Mac keys currently held (HID slot keys only; modifiers ride flags).
    @ObservationIgnored var pressedKeys: Set<UInt16> = []
    /// Caps Lock state last toggled on the phone UHID device.
    @ObservationIgnored var capsSent = false
    @ObservationIgnored var blackFrameWork: DispatchWorkItem?
    /// Black streak ADB-confirmed as NOT FLAG_SECURE (e.g. ChatGPT/X dark
    /// UI): stay suppressed until a cheap tier-1 scan sees content again.
    /// One-shot per streak — never polled.
    @ObservationIgnored var blackSuppressed = false
    /// True between the 350ms timer firing and the ADB verdict landing, so
    /// sustained black frames cannot schedule duplicate confirms.
    @ObservationIgnored var blackConfirmPending = false
    @ObservationIgnored var blackConfirmTask: Task<Void, Never>?
    /// Bumped whenever a black streak ends, invalidating in-flight confirms.
    @ObservationIgnored var blackStreak = UUID()
    /// Last dense streak-exit check; throttles tier-2 to ~2Hz while a
    /// streak is decided, so a wrong verdict self-heals within 0.5s.
    @ObservationIgnored var lastStreakCheckAt: Date = .distantPast

    init(
        adb: AdbRunning,
        defaults: UserDefaults = .standard,
        serial: @escaping () -> String?,
        lowPower: @escaping () -> Bool = { false },
        screenOff: @escaping () -> Bool = { true },
        micForwarding: @escaping () -> Bool = { false },
        closeAppOnExit: @escaping () -> Bool = { true },
        screenshotDirectory: @escaping () -> URL = { MirrorSession.macScreenshotDirectory() },
        screenshotReveal: @escaping () -> Bool = { false },
        isLocked: @escaping () -> Bool = { false },
        phoneClipboard: @escaping (String) -> Void = { _ in },
        onPasteImage: @escaping (Data, String) async -> Bool = { _, _ in false }
    ) {
        self.adb = adb
        self.defaults = defaults
        self.serial = serial
        self.lowPower = lowPower
        self.screenOff = screenOff
        self.micForwarding = micForwarding
        self.closeAppOnExit = closeAppOnExit
        self.screenshotDirectory = screenshotDirectory
        self.screenshotReveal = screenshotReveal
        self.isLocked = isLocked
        self.phoneClipboard = phoneClipboard
        self.onPasteImage = onPasteImage
    }

    @ObservationIgnored var forcedRotation: Int?
    @ObservationIgnored var rotationGeneration = 0

    var lastWakeAt: Date = .distantPast
    /// Timestamp of the last display-off re-assertion to avoid spamming control socket.
    @ObservationIgnored var lastDisplayOffAt: Date = .distantPast
    @ObservationIgnored var displayPowerWork: DispatchWorkItem?
}
