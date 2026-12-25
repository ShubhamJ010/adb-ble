import AppKit
import CoreAudio
import Foundation

/// Event-only detection of "video paused on Mac -> offer to phone".
/// CoreAudio device-running flips 1->0 on pause/stop; screen sleep also fires.
/// No polling, no timers except the 1.5s debounce. File lookup runs only on
/// that event (shortcut: one event-only `lsof` per player pid, ~30ms; upgrade
/// to proc_pidinfo vnode walk only if profiling ever shows it).
final class LocalMediaWatcher {
    var onPause: (() -> Void)?
    var onResume: (() -> Void)?

    private var isRunning = false
    private var audioAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    private var audioBlock: AudioObjectPropertyListenerBlock?
    private var sleepObserver: NSObjectProtocol?
    private var wasAudioRunning: UInt32 = 1
    private var debounce: DispatchWorkItem?
    private let queue = DispatchQueue(label: "in.sj010.adbble.mediawatcher")

    static let playerNames: Set<String> = ["IINA", "mpv", "VLC", "QuickTime Player", "Infuse", "Elmedia Player"]
    static let playerBundleIDs: Set<String> = ["com.colliderli.iina", "org.videolan.vlc", "com.apple.QuickTimePlayerX",
                                                  "com.firecore.infuse", "com.elmedia.elmediaplayer", "io.mpv"]
    static let videoExts: Set<String> = ["mkv", "mp4", "mov", "webm", "avi", "m4v"]

    static func isBrowserBundleID(_ bundleID: String) -> Bool {
        guard !bundleID.isEmpty else { return false }
        return (browsers + configuredBrowsers()).contains { $0.bundleID == bundleID }
    }

    static func isLocalPlayerBundleID(_ bundleID: String) -> Bool {
        !bundleID.isEmpty && playerBundleIDs.contains(bundleID)
    }

    /// True when two URLs point to the same resource ignoring timestamp `t`.
    static func urlsMatchIgnoringTime(_ a: URL, _ b: URL) -> Bool {
        func key(_ url: URL) -> String {
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            var host = (comps?.host ?? "").lowercased()
            if host.hasPrefix("www.") { host.removeFirst(4) }
            comps?.host = host
            comps?.fragment = nil
            let filtered = comps?.queryItems?.filter { $0.name != "t" }
            comps?.queryItems = (filtered?.isEmpty == false) ? filtered : nil
            return comps?.url?.absoluteString ?? url.absoluteString
        }
        return key(a) == key(b)
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        let queue = self.queue
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            var value: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var a = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &value) == noErr else { return }
            DispatchQueue.main.async { self.audioFlipped(running: value) }
        }
        audioBlock = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &audioAddr, queue, block)
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleOffer(immediate: true)
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        debounce?.cancel()
        debounce = nil
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        if let audioBlock {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &audioAddr, queue, audioBlock)
            self.audioBlock = nil
        }
    }

    private func audioFlipped(running: UInt32) {
        let prev = wasAudioRunning
        wasAudioRunning = running
        guard prev != running else { return }
        if running == 0 {
            scheduleOffer(immediate: false)
        } else {
            debounce?.cancel()
            debounce = nil
            onResume?()
        }
    }

    private func scheduleOffer(immediate: Bool) {
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onPause?() }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediate ? 0.5 : 1.5), execute: work)
    }

    /// (bundleID, script) for browsers whose active tab we can read via
    /// AppleScript. All running browsers are scanned (frontmost first):
    /// the Stream tap lives in AdbBle's menu, so AdbBle is frontmost then.
    static let browsers: [(bundleID: String, script: String)] = [
        ("com.apple.Safari", #"tell application "Safari" to return {URL of current tab of front window, name of current tab of front window}"#),
        ("com.google.Chrome", #"tell application "Google Chrome" to return {URL of active tab of front window, title of active tab of front window}"#),
        ("net.imput.helium", #"tell application "Helium" to return {URL of active tab of front window, title of active tab of front window}"#),
        ("com.ardia.browser", #"tell application "Ardia" to return {URL of active tab of front window, title of active tab of front window}"#),
        ("company.thebrowser.Browser", #"tell application "Arc" to return {URL of active tab of front window, title of active tab of front window}"#),
        ("com.brave.Browser", #"tell application "Brave Browser" to return {URL of active tab of front window, title of active tab of front window}"#),
        ("com.microsoft.edgemac", #"tell application "Microsoft Edge" to return {URL of active tab of front window, title of active tab of front window}"#),
        ("dev.serafim.fast", #"tell application "Yab" to return {URL of active tab of front window, title of active tab of front window}"#),
    ]

    /// Extra Chromium-family browsers from `UserDefaults` array `extraBrowsers`
    /// (`"AppName"` or `"bundleID:AppName"`). Appended to `browsers`; needs
    /// AppleScript tab support (Chromium forks inherit it).
    static let extraBrowsersKey = "extraBrowsers"

    static func configuredBrowsers(defaults: UserDefaults = .standard) -> [(bundleID: String, script: String)] {
        let running = NSWorkspace.shared.runningApplications
        return (defaults.stringArray(forKey: extraBrowsersKey) ?? []).compactMap { raw in
            let parts = raw.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let appName = parts.last, !appName.isEmpty else { return nil }
            let explicit = parts.count == 2 ? parts[0] : ""
            let bundleID = explicit.isEmpty
                ? running.first { $0.localizedName == appName }?.bundleIdentifier ?? ""
                : explicit
            guard !bundleID.isEmpty else { return nil }
            let safe = appName.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let script = "tell application \"\(safe)\" to return {URL of active tab of front window, title of active tab of front window}"
            return (bundleID, script)
        }
    }

    /// Tab matches the paused Now Playing item. Title normally suffices;
    /// artist rescues sites whose MR title is an episode/track name while
    /// the tab (and MR artist) carry the series/show name.
    /// shortcut: artist-only match can false-offer a same-artist tab when
    /// music pauses; upgrade: read MR media type and require video.
    static func matchesPreferred(tabTitle: String, title: String?, artist: String?) -> Bool {
        if let title, !title.isEmpty, titlesMatch(tabTitle, title) { return true }
        if let artist, !artist.isEmpty, titlesMatch(tabTitle, artist) { return true }
        return false
    }

    /// Active tab of a running browser. `preferredTitle`/`preferredArtist`
    /// (Now Playing, when known) win over tab order. Completion fires on main queue.
    func currentBrowserMedia(videoOnly: Bool, preferredTitle: String? = nil, preferredArtist: String? = nil,
                             completion: @escaping ((url: URL, title: String)?) -> Void) {
        queue.async {
            let running = NSWorkspace.shared.runningApplications
            let frontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            let all = Self.browsers + Self.configuredBrowsers()
            let ordered = all.sorted { ($0.bundleID == frontID && $1.bundleID != frontID) }
            var candidates: [(url: URL, title: String)] = []
            for browser in ordered where running.contains(where: { $0.bundleIdentifier == browser.bundleID }) {
                guard let appleScript = NSAppleScript(source: browser.script) else { continue }
                var error: NSDictionary?
                let desc = appleScript.executeAndReturnError(&error)
                guard desc.numberOfItems >= 2,
                      let rawURL = desc.atIndex(1)?.stringValue,
                      let url = URL(string: rawURL.trimmingCharacters(in: .whitespaces)),
                      url.scheme == "http" || url.scheme == "https",
                      !Self.isCallSite(url) else { continue }
                let title = Self.cleanedTabTitle(desc.atIndex(2)?.stringValue ?? "")
                guard !Self.isCallTitle(title) else { continue }
                candidates.append((url, title))
            }
            var result: (url: URL, title: String)?
            // MR title/artist match beats the host allowlist: paused media
            // naming this tab is stronger evidence than the site's domain.
            if preferredTitle != nil || preferredArtist != nil {
                result = candidates.first {
                    Self.matchesPreferred(tabTitle: $0.title, title: preferredTitle, artist: preferredArtist)
                }
            }
            if result == nil, videoOnly {
                result = candidates.first { Self.isVideoURL($0.url) }
            }
            if result == nil, !videoOnly {
                result = candidates.first
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Video-call / meeting sites: never offer these tabs to the phone.
    /// shortcut: host list, add a domain when seen; self-hosted Jitsi/custom
    /// rooms on unknown hosts slip through (title guard in Device tab is backup).
    static func isCallSite(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        let suffixes = ["meet.google.com", "zoom.us", "zoom.com", "teams.microsoft.com",
                        "teams.live.com", "webex.com", "whereby.com", "jit.si", "goto.com",
                        "gotomeeting.com", "gotowebinar.com", "ringcentral.com", "dialpad.com",
                        "8x8.com", "bluejeans.com", "lifesize.com", "pexip.com", "chime.aws",
                        "facetime.apple.com", "skype.com", "livestorm.co", "on24.com",
                        "clickmeeting.com", "demio.com"]
        if suffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
        return host == "discord.com" && url.path.hasPrefix("/channels/")
    }

    static func isCallTitle(_ title: String) -> Bool {
        let t = title.lowercased()
        return t.hasPrefix("meet -") || t.hasPrefix("google meet") || t.hasPrefix("zoom")
            || t.contains("microsoft teams") || t.hasPrefix("webex") || t.hasPrefix("jitsi meet")
    }

    static func isVideoURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        let path = url.path.lowercased()
        if path.hasSuffix(".mp4") || path.hasSuffix(".m3u8") { return true }
        if host.contains("youtube.com") { return path.hasPrefix("/watch") || path.hasPrefix("/shorts/") }
        if host == "youtu.be" { return true }
        if host.contains("twitch.tv") || host.contains("vimeo.com") { return true }
        if host.contains("netflix.com") { return path.hasPrefix("/watch") }
        if host.contains("bilibili.com") { return path.hasPrefix("/video/") }
        return false
    }

    /// Now Playing titles carry suffixes the cleaned tab title drops
    /// (" - YouTube"), so resume matching is fuzzy, not exact. Substring
    /// matches need 4+ chars on the short side, or "Up" matches everything.
    static func titlesMatch(_ a: String, _ b: String) -> Bool {
        let x = cleanedTabTitle(a)
        let y = cleanedTabTitle(b)
        if x == y { return !x.isEmpty }
        guard min(x.count, y.count) >= 4 else { return false }
        return x.localizedCaseInsensitiveContains(y)
            || y.localizedCaseInsensitiveContains(x)
    }

    static func cleanedTabTitle(_ title: String) -> String {
        var t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = t.range(of: #"^\(\d+\)\s*"#, options: .regularExpression) {
            t.removeSubrange(range)
        }
        if t.hasSuffix(" - YouTube") { t = String(t.dropLast(" - YouTube".count)) }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Current video file opened by a known player, if any. Event/manual only.
    /// Runs off-main (lsof wait must never block UI); completion on main.
    func currentVideoFile(completion: @escaping (URL?) -> Void) {
        queue.async {
            var found: URL?
            for pid in self.playerPIDs() {
                if let url = self.videoFile(forPID: pid) { found = url; break }
            }
            DispatchQueue.main.async { completion(found) }
        }
    }

    private func playerPIDs() -> [pid_t] {
        var pids: [pid_t] = []
        // Running GUI apps first (cheap, covers IINA/QuickTime/VLC.app).
        for app in NSWorkspace.shared.runningApplications where Self.playerNames.contains(app.localizedName ?? "")
            || Self.playerBundleIDs.contains(app.bundleIdentifier ?? "") {
            pids.append(app.processIdentifier)
        }
        // CLI mpv has no bundle entry; one proc_listpids scan on the event only.
        let count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        if count > 0 {
            var buffer = [Int32](repeating: 0, count: Int(count) + 16)
            let n = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &buffer, Int32(buffer.count * MemoryLayout<Int32>.size))
            if n > 0 {
                for pid in buffer[..<(Int(n) / MemoryLayout<Int32>.size)] where pid > 0 && !pids.contains(pid) {
                    var nameBuf = [CChar](repeating: 0, count: 256)
                    guard proc_name(pid, &nameBuf, UInt32(nameBuf.count)) > 0 else { continue }
                    if Self.playerNames.contains(String(cString: nameBuf)) { pids.append(pid) }
                }
            }
        }
        return pids
    }

    private func videoFile(forPID pid: pid_t) -> URL? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-a", "-p", "\(pid)", "-Fn"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        // Read before waiting: output > pipe buffer deadlocks waitUntilExit.
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        proc.waitUntilExit()
        var best: URL?
        var bestSize: Int64 = 0
        for line in out.split(separator: "\n") where line.hasPrefix("n/") {
            let path = String(line.dropFirst())
            guard Self.videoExts.contains((path as NSString).pathExtension.lowercased()) else { continue }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  (attrs[.type] as? FileAttributeType) == .typeRegular,
                  let size = attrs[.size] as? Int64, size > 1024 * 1024, size > bestSize else { continue }
            bestSize = size
            best = URL(fileURLWithPath: path)
        }
        return best
    }
}
