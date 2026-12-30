import AppKit
import CoreGraphics
import Foundation
import Observation

@Observable
final class AppModel {
    // MARK: - Navigation

    /// Opens the on-demand Settings window. Set once by the app delegate; nil
    /// in snapshot builds and tests.
    @ObservationIgnored var onOpenSettings: (() -> Void)?

    let ble = BleLink()

    @ObservationIgnored let device = DeviceStore()
    @ObservationIgnored let onDemand = OnDemandStore()
    @ObservationIgnored let storage = StorageStore()
    /// Live folder-sync session state. Rule persistence stays in `FolderSyncStore`.
    @ObservationIgnored let folderSyncSession = FolderSyncSessionStore()
    @ObservationIgnored let media = MediaStore()
    @ObservationIgnored let transferStore = TransferStore()
    @ObservationIgnored let macShare = MacShareStore()
    @ObservationIgnored let control = ControlStore()
    @ObservationIgnored let clipboard = ClipboardStore()
    @ObservationIgnored let notifications = NotificationStore()
    @ObservationIgnored let appList = AppListStore()

    static let streamOfferTTLOptions = [1, 2, 5, 10]
    static let streamIdleOptions = [2, 5, 10, 15, 30]

    static let mirrorAutoPocketDelayOptions = [15, 30, 60, 120]

    static let mirrorPocketAutoHideDelayOptions = [3, 5, 10, 15, 30]

    /// Mount the phone's `/sdcard` in Finder automatically when BLE connects.
    static let headlessIdleOptions = [5, 10, 15, 30, 60]
    static let headlessSettleOptions = [3, 5, 10, 15]

    static let maxImageBytes = 12 * 1024 * 1024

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
    @ObservationIgnored lazy var link: LinkStore = LinkStore(
        dependencies: .init(
            ble: ble,
            settings: settings,
            setup: setup,
            device: { [weak self] in self?.device },
            onDemand: { [weak self] in self?.onDemand },
            deviceSwitch: { [weak self] in self?.deviceSwitch },
            clipboard: { [weak self] in self?.clipboard },
            media: { [weak self] in self?.media },
            notifications: { [weak self] in self?.notifications },
            appList: { [weak self] in self?.appList },
            folderSyncSession: { [weak self] in self?.folderSyncSession },
            storage: { [weak self] in self?.storage },
            stream: { [weak self] in self?.stream },
            caffeinate: { [weak self] in self?.caffeinate },
            macShare: { [weak self] in self?.macShare },
            ensureControlServer: { [weak self] in self?.control.ensureControlServer() },
            appendLog: { [weak self] in self?.appendLog($0) },
            setSmartAutoSync: { [weak self] in self?.settings.isSmartAutoSync = $0 },
            setErrorText: { [weak self] in self?.device.errorText = $0 }
        )
    )
    @ObservationIgnored lazy var caffeinate: CaffeinateStore = CaffeinateStore(
        isBleConnected: { [weak self] in self?.link.isGattConnected ?? false },
        isScreenLocked: { [weak self] in self?.control.screenLockedProvider() ?? false },
        log: { [weak self] text in self?.appendLog(text) }
    )
    @ObservationIgnored lazy var stream: StreamStore = StreamStore(
        dependencies: .init(
            isGattConnected: { [weak self] in self?.link.isGattConnected ?? false },
            isAutoVideoHandoverEnabled: { [weak self] in self?.settings.isAutoVideoHandoverEnabled ?? false },
            streamSendResumePos: { [weak self] in self?.settings.streamSendResumePos ?? false },
            streamCancelOnResume: { [weak self] in self?.settings.streamCancelOnResume ?? false },
            streamOfferTTLMinutes: { [weak self] in self?.settings.streamOfferTTLMinutes ?? 2 },
            streamIdleMinutes: { [weak self] in self?.settings.streamIdleMinutes ?? 5 },
            streamHoldSleep: { [weak self] in self?.settings.streamHoldSleep ?? false },
            lastMediaInfo: { [weak self] in self?.media.lastMediaInfo },
            fetchMediaInfoOnce: { [weak self] completion in self?.media.mediaRemoteSource.fetchOnce(completion: completion) },
            refreshMediaRemote: { [weak self] in self?.media.mediaRemoteSource.refresh() },
            updateMediaRemoteHelper: { [weak self] in self?.media.updateMediaRemoteHelper() },
            writeCommand: { [weak self] opcode, body in
                if let body {
                    self?.ble.writeNotifCommand(opcode: opcode, body: body)
                } else {
                    self?.ble.writeNotifCommand(opcode: opcode)
                }
            },
            log: { [weak self] text in self?.appendLog(text) }
        )
    )
    @ObservationIgnored lazy var deviceSwitch: DeviceSwitchStore = DeviceSwitchStore(
        dependencies: .init(
            registry: { [weak self] in self?.setup.registry ?? [] },
            deviceName: { [weak self] in self?.device.deviceName },
            endpoint: { [weak self] in self?.settings.endpoint },
            isConnected: { [weak self] in self?.link.isGattConnected ?? false },
            isBluetoothOn: { [weak self] in self?.link.bluetoothOK ?? false },
            timeout: { [weak self] in self?.settings.timeout ?? 0 },
            setAdvertisementFilter: { [weak self] filter in self?.ble.advertisementFilter = filter },
            beginSwitchLink: { [weak self] name, probeTimeout in
                guard let self else { return }
                self.link.smartLinkPhase = .reconnecting
                self.ble.stop()
                if self.link.isGattConnected {
                    self.ble.disconnectGatt()
                }
                self.link.cancelReconnect()
                self.link.backoffStep = 0
                if self.link.wantsLiveLink {
                    self.link.beginLinkSession(reason: "switch to \(name)")
                } else {
                    self.link.probeSmartLink(timeout: probeTimeout, successLog: "switched")
                }
            },
            forceReconnect: { [weak self] in self?.link.forceReconnectSmartLink() },
            log: { [weak self] text in self?.appendLog(text) }
        )
    )
    static let maxLogLines = DeviceStore.maxLogLines

    func appendLog(_ text: String) {
        device.appendLog(text)
    }

    static func defaultScreenLockedCheck() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) == true
    }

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
        defaults.register(defaults: AppModelSettingsStore.defaultRegistrations)
        self.settings = AppModelSettingsStore(defaults: defaults)
        cachedAdbEndpoint = AdbEndpointCache.load(from: adbEndpointCacheURL)
        device.phoneTheme = PhoneTheme.loadCached(from: defaults, key: Keys.phoneTheme)
        let storedLimit = defaults.object(forKey: Keys.topAppLimit) as? Int
        appList.topAppLimit = min(12, max(1, storedLimit ?? 5))
        appList.isTopAppsNotifEnabled = defaults.object(forKey: Keys.topAppsNotifEnabled) as? Bool ?? true
        let storedMirrorLimit = defaults.object(forKey: Keys.mirrorTopAppLimit) as? Int
        appList.mirrorTopAppLimit = min(12, max(1, storedMirrorLimit ?? 10))
        appList.mirrorLaunchCounts = (defaults.dictionary(forKey: Keys.mirrorLaunchCounts) as? [String: Int]) ?? [:]
        appList.pinnedMirrorPackages = Set(defaults.stringArray(forKey: Keys.pinnedMirrorPackages) ?? [])
        clipboard.clipRetentionHours = initialRetention
        self.clipStore.setRetentionHours(initialRetention)
        notifications.appSounds = (defaults.dictionary(forKey: Keys.appSounds) as? [String: String]) ?? [:]
        if let histData = defaults.data(forKey: Keys.notifHistory),
           let decoded = try? JSONDecoder().decode([NotifEntry].self, from: histData) {
            notifications.notifHistory = decoded
        }
        ble.autoGattConnect = defaults.object(forKey: Keys.autoGattConnect) as? Bool ?? true
        configureCallbacks()
        finishInitialization(startsControlServer: startsControlServer)
    }

    private func finishInitialization(startsControlServer: Bool) {
        ble.pairToken = PairToken.bytes
        setup.onAdbUsed = { [weak self] in
            self?.device.hasStartedAdb = true
        }
        setup.onPairTokenWritten = { [weak self] in
            guard let self else { return }
            self.ble.writePairToken()
            if !self.link.isGattConnected && self.link.wantsLiveLink {
                self.link.forceReconnectSmartLink()
            }
        }
        ble.prepare()

        // Restore persistent log history from ~/Library/Logs/AdbBle/app.log
        let historicalLogs = PersistentLogStore.shared.loadRecentEntries(limit: Self.maxLogLines)
        if !historicalLogs.isEmpty {
            self.device.logs = historicalLogs
        }

        macShare.refreshMacShareGate()
        appendLog("ready")

        // A hard kill skips the unmount, and the orphaned NetFS mount freezes
        // every app that stats /Volumes until it is detached. One shot, off main.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = StorageMountDoctor.sweepStaleLoopbackMounts()
            guard !outcome.cleared.isEmpty || !outcome.stuck.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                for path in outcome.cleared {
                    self.appendLog("storage: dropped dead mount \(path)")
                }
                for path in outcome.stuck {
                    self.appendLog("storage: dead mount stuck \(path) · reboot clears it")
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Drop the mount while the GATT link can still tell the Android to stop.
            self?.caffeinate.stop(reason: "app quit")
            self?.control.cancelControlEnsureTimer()
            self?.control.controlServer?.stop()
            self?.media.mediaRemoteSource.stop()
            self?.stream.stopStream(sendCancel: false)
            self?.macShare.stopMacShare()
            self?.macShare.macSharePathMonitor.cancel()
            self?.storage.unmountStorage(synchronous: true)
            self?.device.shutdownAdbForQuit()
        }

        link.observeSystemWake()
        macShare.observeMacSharePath()
        self.clipStore.prune()
        clipboard.publishClipboardState()
        ble.setPasteboardNotificationEnabled(settings.isClipboardNotifyEnabled)
        link.applySmartSyncState()
        // Throwaway snapshot models must not steal the live app's socket.
        if startsControlServer {
            control.applyControlServerState()
        }
    }
}
