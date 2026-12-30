import XCTest
@testable import AdbBle

extension AdbSetupTests {
    func testInstalledVersionCodeViaShell() async {
        let adb = MockAdbRunner()
        adb.shellOutputs["dumpsys package com.example.app"] =
            "    versionCode=123 minSdk=26 targetSdk=35\n    installerVersionCode=99"
        let have = await adb.installedVersionCode("com.example.app", serial: "s1")
        XCTAssertEqual(have, 123)
        let absent = await adb.installedVersionCode("com.absent.app", serial: "s1")
        XCTAssertNil(absent)
    }

    func makeDefaults() -> (UserDefaults, String) {
        let suite = "in.sj010.adbble.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    func saveSetupIdentity(_ identity: String, serial: String, defaults: UserDefaults) {
        let record = SetupDeviceRecord(
            identity: identity,
            serial: serial,
            name: "OnePlus 8T",
            model: "KB2001",
            pairedAt: Date()
        )
        defaults.set(try! JSONEncoder().encode([record]), forKey: SetupConfig.devicesKey)
    }

    func testAdbDeviceParsingAndIdentity() {
        let raw = """
        List of devices attached
        * daemon started successfully
        192.168.1.80:41929     device product:OP8T model:KB2001 transport_id:2
        RZ8N12345              unauthorized usb:1-1 transport_id:1
        192.168.1.90:37000     offline transport_id:3
        """
        let devices = AdbDevice.parse(raw)
        XCTAssertEqual(devices.count, 3)

        XCTAssertTrue(devices[0].isReady)
        XCTAssertEqual(devices[0].displayName, "KB2001")
        XCTAssertEqual(devices[0].identity, "192.168.1.80")

        XCTAssertTrue(devices[1].needsApproval)
        XCTAssertEqual(devices[1].identity, "RZ8N12345")

        XCTAssertTrue(devices[2].isOffline)

        var withHw = devices[0]
        withHw.hardwareId = "HW-999"
        XCTAssertEqual(withHw.identity, "HW-999")
    }

    func testAdbStateAndTelemetryDecoding() {
        let activeBytes: [UInt8] = [0x01, 0xA3, 0xC9, 192, 168, 1, 80] // port 41929
        XCTAssertEqual(
            AdbState(controlPayload: Data(activeBytes)),
            .active(Endpoint(ip: "192.168.1.80", port: 41929))
        )

        let zeroIpBytes: [UInt8] = [0x01, 0xA3, 0xC9, 0, 0, 0, 0]
        XCTAssertEqual(AdbState(controlPayload: Data(zeroIpBytes)), .error)

        let zeroPortBytes: [UInt8] = [0x01, 0x00, 0x00, 192, 168, 1, 80]
        XCTAssertEqual(AdbState(controlPayload: Data(zeroPortBytes)), .error)

        let cbor = CborCodec.encode([
            "bat": 78,
            "chg": true,
            "rng": 1,
            "dnd": 2,
            "nc": 2,
            "name": "OnePlus 8T",
            "scr": true,
            "fg": "com.example.chat",
            "prev": "com.example.mail",
            "vc": 50,
            "ver": "0.0.50",
            "bld": "32c6586a",
            "perm": ["bt": true, "shizuku": false] as [String: Any],
            "thm": ["p": 0x6750A4, "pd": 0xD0BCFF, "s": 0x625B71] as [String: Any],
        ] as [String: Any])
        let telemetry = DeviceTelemetry(cborData: cbor)
        XCTAssertEqual(telemetry?.appVersionCode, 50)
        XCTAssertEqual(telemetry?.appVersionName, "0.0.50")
        XCTAssertEqual(telemetry?.appBuild, "32c6586a")
        XCTAssertEqual(telemetry?.permissions, ["bt": true, "shizuku": false])
        XCTAssertEqual(telemetry?.ringerMode, .vibrate)
        XCTAssertEqual(telemetry?.dndFilter, 2)
        XCTAssertEqual(telemetry?.foregroundApp, "com.example.chat")
        XCTAssertEqual(telemetry?.previousApp, "com.example.mail")
        XCTAssertEqual(telemetry?.isScreenOn, true)
        XCTAssertEqual(telemetry?.theme, PhoneTheme(primary: 0x6750A4, primaryDark: 0xD0BCFF, secondary: 0x625B71))

        XCTAssertTrue(OnDemandStore.isPhoneUpdateNeeded(phoneVersionCode: 49, phoneBuild: "abcd1234", bundledVersionCode: 50, bundledBuild: "abcd1234"))
        XCTAssertTrue(OnDemandStore.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: nil, bundledVersionCode: 50, bundledBuild: "32c6586a"))
        XCTAssertTrue(OnDemandStore.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: "deadbeef", bundledVersionCode: 50, bundledBuild: "32c6586a"))
        XCTAssertFalse(OnDemandStore.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: "32c6586a", bundledVersionCode: 50, bundledBuild: "32c6586a"))
        XCTAssertFalse(OnDemandStore.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: "deadbeef", bundledVersionCode: 50, bundledBuild: nil))
    }

    @MainActor
    func testPhoneThemePersistsAcrossModelLaunches() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertNil(first.device.phoneTheme)

        let expected = PhoneTheme(primary: 0x6750A4, primaryDark: 0xD0BCFF, secondary: 0x625B71)
        first.device.applyTelemetry(DeviceTelemetry(
            batteryPct: 80,
            isCharging: false,
            ringerMode: .normal,
            notificationCount: 0,
            theme: expected
        ))
        XCTAssertEqual(first.device.phoneTheme, expected)

        let relaunched = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertEqual(relaunched.device.phoneTheme, expected)
    }

    @MainActor
    func testPhoneDndFilterFromTelemetry() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertFalse(model.notifications.isPhoneDndOn)

        // PRIORITY (2), NONE (3), and ALARMS (4) are DND on; ALL (1) is off.
        for filter in [2, 3, 4] {
            model.device.applyTelemetry(DeviceTelemetry(
                batteryPct: 80, isCharging: false, ringerMode: .normal,
                dndFilter: filter, notificationCount: 0
            ))
            XCTAssertEqual(model.notifications.phoneDndFilter, filter)
            XCTAssertTrue(model.notifications.isPhoneDndOn)
        }
        model.device.applyTelemetry(DeviceTelemetry(
            batteryPct: 80, isCharging: false, ringerMode: .normal,
            dndFilter: 1, notificationCount: 0
        ))
        XCTAssertFalse(model.notifications.isPhoneDndOn)
    }

    @MainActor
    func testMirrorHoverFocusDefaultsTrueAndPersistsToggle() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertTrue(model.settings.isMirrorHoverFocusEnabled)

        model.settings.isMirrorHoverFocusEnabled = false
        let relaunched = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertFalse(relaunched.settings.isMirrorHoverFocusEnabled)
    }

    @MainActor
    func testSetupRegistryMigrationAndPreferences() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let legacy = SetupDeviceRecord(
            identity: "192.168.1.80",
            serial: "192.168.1.80:40001",
            name: "OnePlus 8T",
            model: "KB2001",
            pairedAt: Date(timeIntervalSince1970: 100)
        )
        defaults.set(try! JSONEncoder().encode([legacy]), forKey: SetupConfig.devicesKey)

        let adb = MockAdbRunner()
        adb.devicesToList = [AdbDevice(serial: "192.168.1.80:42555", model: "KB2001", state: "device")]
        adb.hardwareIds["192.168.1.80:42555"] = "OP8T-HW-1"
        adb.shellOutputs["settings get secure sysui_qs_tiles"] = "wifi,custom(\(SetupConfig.tileComponent))"

        let coordinator = SetupCoordinator(adb: adb, defaults: defaults)
        await coordinator.refreshDevices()

        XCTAssertEqual(coordinator.registry.count, 1)
        XCTAssertEqual(coordinator.registry.first?.identity, "OP8T-HW-1")
        XCTAssertEqual(coordinator.registry.first?.serial, "192.168.1.80:42555")

        coordinator.preferences.pinQuickTile = true
        await coordinator.applyPreferences()
        XCTAssertEqual(coordinator.step, .done)
        XCTAssertEqual(coordinator.pairResult, .success("Linked"))
        XCTAssertEqual(coordinator.preferenceResults[.pinQuickTile], .success("Already pinned"))
        XCTAssertFalse(adb.shellCommands.contains { $0.contains("add-tile") })
        XCTAssertTrue(adb.shellCommands.contains { $0.contains("allow_listener") })
    }

    @MainActor
    func testManualAdbConnectFailureSurfacesErrorAndDoesNotProbe() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let adb = MockAdbRunner()
        adb.connectError = AdbRunner.AdbError.failed("Wireless ADB refused the connection")
        let model = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: tempCacheURL())
        model.settings.autoConnect = false
        model.link.isGattConnected = true
        model.settings.endpoint = Endpoint(ip: "192.168.1.80", port: 41929)

        model.device.adbConnect()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(model.device.isAdbConnected)
        XCTAssertFalse(model.link.isProbing)
        XCTAssertEqual(model.settings.endpoint?.port, 0)
        XCTAssertEqual(model.device.errorText, "Wireless ADB refused the connection")

        model.device.adbDisconnect()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertGreaterThanOrEqual(adb.killServerCount, 1)
        XCTAssertNil(model.device.errorText)
    }

    @MainActor
    func testChooseExternalApkResetsSignerForVerification() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let coordinator = SetupCoordinator(adb: MockAdbRunner(), defaults: defaults)
        let customUrl = URL(fileURLWithPath: "/tmp/custom-debug.apk")
        XCTAssertFalse(SetupConfig.isBundledAPK(path: customUrl.path))

        coordinator.signerMatches = true
        coordinator.signerDigest = "deadbeef"
        coordinator.chooseAPK(customUrl)

        XCTAssertEqual(coordinator.apkPath, customUrl.path)
        XCTAssertNil(coordinator.signerMatches)
        XCTAssertNil(coordinator.signerDigest)
    }

    func testBatchedGrantAppAccessParsesFailures() async {
        let mock = MockAdbRunner()
        mock.shellFallbackOutput = "FAIL:POST_NOTIFICATIONS\nFAIL:Usage access\n"
        let failures = await mock.grantAppAccess(serial: "192.168.1.80:40477")
        XCTAssertEqual(mock.shellCommands.count, 1)
        let script = mock.shellCommands.first?.joined(separator: " ") ?? ""
        XCTAssertTrue(script.contains("fast_advertise true"))
        XCTAssertTrue(script.contains("SYSTEM_ALERT_WINDOW allow"))
        XCTAssertEqual(failures, ["POST_NOTIFICATIONS", "Usage access"])
    }

    func tempAPK() -> (url: URL, cleanup: () -> Void) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("adbble-setup-\(UUID().uuidString).apk")
        FileManager.default.createFile(atPath: url.path, contents: Data([0x50, 0x4B, 0x03, 0x04]))
        return (url, { try? FileManager.default.removeItem(at: url) })
    }

    @MainActor
    func testHeadlessSetupAddInstallsLinksAndRegisters() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let apk = tempAPK()
        defer { apk.cleanup() }
        let adb = MockAdbRunner()
        adb.devicesToList = [AdbDevice(serial: "USB123", model: "KB2001", state: "device")]
        adb.hardwareIds["USB123"] = "OP8T-HW-1"
        let coordinator = SetupCoordinator(adb: adb, defaults: defaults)
        coordinator.apkPath = apk.url.path
        coordinator.apkVerifier = { _ in true }

        let outcome = await coordinator.runCLI(intent: .addPhone, preferences: .init(pinQuickTile: true), confirm: false)

        XCTAssertTrue(outcome.ok, outcome.message)
        XCTAssertEqual(outcome.result?.completed, true)
        XCTAssertEqual(outcome.result?.intent, "add")
        XCTAssertEqual(outcome.result?.device?.identity, "OP8T-HW-1")
        XCTAssertEqual(outcome.result?.device?.registered, true)
        XCTAssertEqual(outcome.result?.preferences["notificationAccess"], "applied")
        XCTAssertEqual(outcome.result?.preferences["pinQuickTile"], "applied")
        XCTAssertEqual(outcome.result?.preferences["suppressCopiedPopup"], "skipped")
        XCTAssertEqual(coordinator.registry.count, 1)
        XCTAssertEqual(adb.installedPaths.count, 1)
        XCTAssertEqual(adb.installedPaths.first?.serial, "USB123")
        XCTAssertTrue(adb.uninstalledPackages.isEmpty)
        XCTAssertTrue(adb.shellCommands.contains { $0.contains("pair_token") })
        XCTAssertTrue(adb.shellCommands.contains { $0.contains("allow_listener") })
        XCTAssertTrue(adb.shellCommands.contains { $0.contains("add-tile") })
        XCTAssertFalse(outcome.next.isEmpty)
    }

    @MainActor
    func testHeadlessSetupGuidanceForMissingAndBlockedDevices() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let adb = MockAdbRunner()
        let coordinator = SetupCoordinator(adb: adb, defaults: defaults)

        let none = await coordinator.runCLI(intent: .addPhone, preferences: .init(), confirm: false)
        XCTAssertEqual(none.code, "no_device")
        XCTAssertTrue(none.next.contains { $0.contains("--connect") })

        adb.devicesToList = [AdbDevice(serial: "USB123", model: "KB2001", state: "unauthorized")]
        let unauthorized = await coordinator.runCLI(intent: .addPhone, preferences: .init(), confirm: false)
        XCTAssertEqual(unauthorized.code, "device_unauthorized")
        XCTAssertTrue(unauthorized.next.contains { $0.contains("approve") })

        adb.devicesToList = [AdbDevice(serial: "USB123", model: "KB2001", state: "offline")]
        let offline = await coordinator.runCLI(intent: .addPhone, preferences: .init(), confirm: false)
        XCTAssertEqual(offline.code, "device_offline")

        adb.devicesToList = [
            AdbDevice(serial: "A", model: "KB2001", state: "device"),
            AdbDevice(serial: "B", model: "KB2001", state: "device")
        ]
        let multiple = await coordinator.runCLI(intent: .addPhone, preferences: .init(), confirm: false)
        XCTAssertEqual(multiple.code, "multiple_devices")
        XCTAssertTrue(multiple.next.contains { $0.contains("--serial") })

        let missing = await coordinator.runCLI(intent: .addPhone, serial: "NOPE", preferences: .init(), confirm: false)
        XCTAssertEqual(missing.code, "device_not_found")
    }

}
