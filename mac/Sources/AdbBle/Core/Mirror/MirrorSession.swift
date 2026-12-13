import CoreVideo
import Foundation

/// Mirror window state. Main thread only, like `AppModel`: the menu bar button,
/// the window and the engine callbacks all touch it there.
///
/// The session owns one scrcpy stream engine and nothing else. It never retries
/// on its own — a failed mirror shows the reason and waits for the user —
/// because a mirror is a visible window, not a background service.
@Observable
final class MirrorSession {
    enum Phase: Equatable {
        case checking
        case needsScrcpy
        case idle
        case starting
        case live
        case failed(String)

        var statusLabel: String {
            switch self {
            case .checking: return "Checking scrcpy…"
            case .needsScrcpy: return "scrcpy is missing"
            case .idle: return "Ready to mirror"
            case .starting: return "Starting…"
            case .live: return "Mirroring"
            case .failed: return "Stopped"
            }
        }
    }

    private(set) var phase: Phase = .checking
    private(set) var install: ScrcpyInstall?
    /// Latest decoded picture from the stream engine.
    private(set) var latestFrame: CVPixelBuffer?

    /// Set by the window controller on open: start as soon as scrcpy is
    /// located, so opening the window is the only user gesture needed.
    var startWhenReady = false

    @ObservationIgnored private let adb: AdbRunning
    /// ADB serial (`ip:port`) while the transport is live, nil otherwise.
    @ObservationIgnored private let serial: () -> String?
    @ObservationIgnored private var engine: ScrcpyStreamEngine?
    @ObservationIgnored private var locateTask: Task<Void, Never>?
    /// Device display size in pixels (`wm size`), fetched by the panel
    /// controller to aspect-fit the window.
    @ObservationIgnored private(set) var deviceSize: (width: Int, height: Int)?
    @ObservationIgnored private var runID = UUID()
    @ObservationIgnored private var hasLocated = false

    init(
        adb: AdbRunning,
        serial: @escaping () -> String?
    ) {
        self.adb = adb
        self.serial = serial
    }

    var isMirroring: Bool {
        phase == .live || phase == .starting
    }

    // MARK: - scrcpy

    /// Locates scrcpy the first time the window opens. Recheck stays explicit.
    func prepareIfNeeded() {
        guard !hasLocated else { return }
        refreshInstall()
    }

    func refreshInstall() {
        locateTask?.cancel()
        phase = .checking
        locateTask = Task { @MainActor [weak self] in
            let found = await ScrcpyLocator.locate()
            guard let self, !Task.isCancelled else { return }
            self.hasLocated = true
            self.install = found
            self.phase = found == nil ? .needsScrcpy : .idle
            self.locateTask = nil
            if self.startWhenReady, self.phase == .idle {
                self.start()
            }
        }
    }

    // MARK: - Mirror lifecycle

    func start() {
        guard !isMirroring else { return }
        guard let serial = serial() else {
            phase = .failed("ADB is not connected. Connect the phone, then start the mirror.")
            return
        }
        guard let install else {
            phase = .needsScrcpy
            return
        }

        let run = UUID()
        runID = run
        latestFrame = nil
        phase = .starting

        let onExit: (String?) -> Void = { [weak self] error in
            guard let self, self.runID == run else { return }
            self.engine = nil
            self.latestFrame = nil
            self.phase = error.map { Phase.failed($0) } ?? .idle
        }
        let onFrame: (CVPixelBuffer) -> Void = { [weak self] buffer in
            guard let self, self.runID == run else { return }
            self.latestFrame = buffer
            if self.phase == .starting { self.phase = .live }
        }
        let engine = ScrcpyStreamEngine(adb: adb)
        self.engine = engine
        do {
            try engine.start(install: install, serial: serial, onExit: onExit, onFrame: onFrame)
        } catch {
            self.engine = nil
            phase = .failed(error.localizedDescription)
        }
    }

    /// User stop, window close and app quit all land here: kill the engine
    /// now (no grace period to wait out) and cancel any pending locate, so
    /// a closed window cannot spring back to life when scrcpy is found.
    func stop() {
        startWhenReady = false
        runID = UUID()
        locateTask?.cancel()
        locateTask = nil
        engine?.stop()
        engine = nil
        latestFrame = nil
        if phase != .needsScrcpy && phase != .checking {
            phase = .idle
        }
    }

    func restart() {
        stop()
        start()
    }

    func refreshDeviceSize() async {
        guard let serial = serial(),
              let output = try? await adb.shell(["wm", "size"], serial: serial)
        else { return }
        var physical: (width: Int, height: Int)?
        var override: (width: Int, height: Int)?
        for line in output.components(separatedBy: .newlines) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let label = line[..<colon]
            let size = line[line.index(after: colon)...]
                .split(separator: "x")
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard size.count == 2 else { continue }
            if label.contains("Override") {
                override = (size[0], size[1])
            } else if label.contains("Physical") {
                physical = (size[0], size[1])
            }
        }
        deviceSize = override ?? physical
    }
}
