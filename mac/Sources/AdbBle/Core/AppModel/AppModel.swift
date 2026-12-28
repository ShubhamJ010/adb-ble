import AdbBleControl
import AppKit
import CoreBluetooth
import CryptoKit
import Foundation
import Network
import Observation

@Observable
final class AppModel: AppModelState {
    // MARK: - Navigation

    static let streamOfferTTLOptions = [1, 2, 5, 10]
    static let streamIdleOptions = [2, 5, 10, 15, 30]

    static let mirrorAutoPocketDelayOptions = [15, 30, 60, 120]

    static let mirrorPocketAutoHideDelayOptions = [3, 5, 10, 15, 30]

    /// Mount the phone's `/sdcard` in Finder automatically when BLE connects.
    static let headlessIdleOptions = [5, 10, 15, 30, 60]
    static let headlessSettleOptions = [3, 5, 10, 15]

    @ObservationIgnored var inFlightImageTask: Task<Void, Never>?
    static let maxImageBytes = 12 * 1024 * 1024

    /// Slow probe cadence once the back-off chain is exhausted (standby).
    static let sleepProbeInterval: TimeInterval = 60
    /// Stable per-install Basic Auth password. Random hex, never the Mac
    /// login password, regenerated only if storage is wiped.
    let macShareToken: String
    let macSharePort: Int
    let settings: AppModelSettingsStore
    let adb: AdbRunning
    let setup: SetupCoordinator
    let defaults: UserDefaults
    @ObservationIgnored let clipStore: MacClipStore
    /// Global shortcut bindings, shared by the background process and the
    /// on-demand Settings window.
    let shortcuts: ShortcutStore
    let adbEndpointCacheURL: URL
    /// Last phone-reported ADB endpoint, loaded from `adbEndpointCacheURL` at
    /// launch so Connect/Auto ADB can try it before asking the phone again.
    @ObservationIgnored var cachedAdbEndpoint: Endpoint?
    static let maxLogLines = 25

    init(
        adb: AdbRunning = AdbRunner(),
        defaults: UserDefaults = .standard,
        startsControlServer: Bool = true,
        adbEndpointCacheURL: URL = AdbEndpointCache.defaultURL,
        clipStore: MacClipStore? = nil
    ) {
        let storedRetention = defaults.object(forKey: Keys.clipRetentionHours) as? Int
            ?? ClipConstants.defaultRetentionHours
        let initialRetention = MacClipStore.clampRetention(storedRetention)
        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
        let usePersistentStore = startsControlServer && !runningTests
        self.clipStore = clipStore ?? MacClipStore(
            inMemory: !usePersistentStore,
            retentionHours: initialRetention
        )
        self.adb = adb
        self.defaults = defaults
        self.shortcuts = ShortcutStore(defaults: defaults)
        self.adbEndpointCacheURL = adbEndpointCacheURL
        self.setup = SetupCoordinator(adb: adb, defaults: defaults)
        if let storedToken = defaults.string(forKey: Keys.macShareToken), storedToken.count >= 16 {
            self.macShareToken = storedToken
        } else {
            let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            defaults.set(token, forKey: Keys.macShareToken)
            self.macShareToken = token
        }
        let initialPort = defaults.integer(forKey: Keys.macSharePort)
        self.macSharePort = initialPort > 0 ? initialPort : 52811
        defaults.register(defaults: AppModel.defaultRegistrations)
        self.settings = AppModelSettingsStore(defaults: defaults)
        super.init()
        cachedAdbEndpoint = AdbEndpointCache.load(from: adbEndpointCacheURL)
        phoneTheme = PhoneTheme.loadCached(from: defaults, key: Keys.phoneTheme)
        let storedLimit = defaults.object(forKey: Keys.topAppLimit) as? Int
        topAppLimit = min(12, max(1, storedLimit ?? 5))
        isTopAppsNotifEnabled = defaults.object(forKey: Keys.topAppsNotifEnabled) as? Bool ?? true
        let storedMirrorLimit = defaults.object(forKey: Keys.mirrorTopAppLimit) as? Int
        mirrorTopAppLimit = min(12, max(1, storedMirrorLimit ?? 10))
        mirrorLaunchCounts = (defaults.dictionary(forKey: Keys.mirrorLaunchCounts) as? [String: Int]) ?? [:]
        pinnedMirrorPackages = Set(defaults.stringArray(forKey: Keys.pinnedMirrorPackages) ?? [])
        clipRetentionHours = initialRetention
        self.clipStore.setRetentionHours(initialRetention)
        appSounds = (defaults.dictionary(forKey: Keys.appSounds) as? [String: String]) ?? [:]
        if let histData = defaults.data(forKey: Keys.notifHistory),
           let decoded = try? JSONDecoder().decode([NotifEntry].self, from: histData) {
            notifHistory = decoded
        }
        ble.autoGattConnect = defaults.object(forKey: Keys.autoGattConnect) as? Bool ?? true
        configureCallbacks()
        finishInitialization(startsControlServer: startsControlServer)

    }

    // MARK: - Derived UI state

    // MARK: - Settings Commands

}
