import XCTest
@testable import AdbBle

final class MockAdbRunner: AdbRunning {
    var hasExecutable = true
    var serverRunning = false
    var devicesToList: [AdbDevice] = []
    var hardwareIds: [String: String] = [:]
    var connectError: Error?
    var pairError: Error?
    var installError: Error?
    var uninstallError: Error?
    var readySerials: Set<String> = []
    var installedPackages: Set<String> = []
    var shellOutputs: [String: String] = [:]
    var shellFallbackOutput = ""
    var shellErrorForCommand: ((_ cmd: [String]) -> Error?)?

    private(set) var shellCommands: [[String]] = []
    private(set) var connectedAddresses: [String] = []
    private(set) var disconnectedEndpoints: [Endpoint] = []
    private(set) var pairCalls: [(address: String, code: String)] = []
    private(set) var installedPaths: [(path: String, serial: String)] = []
    private(set) var uninstalledPackages: [(package: String, serial: String)] = []
    private(set) var killServerCount = 0

    func pair(endpoint: Endpoint, code: String) async throws -> String {
        pairCalls.append((endpoint.address, code))
        if let pairError { throw pairError }
        return "Successfully paired"
    }

    func connect(to endpoint: Endpoint) async throws -> String {
        connectedAddresses.append(endpoint.address)
        if let connectError { throw connectError }
        return "connected to \(endpoint.address)"
    }

    func disconnect(_ endpoint: Endpoint) async throws -> String {
        disconnectedEndpoints.append(endpoint)
        return "disconnected \(endpoint.address)"
    }

    func isReady(serial: String) async -> Bool { readySerials.contains(serial) }
    func killServer() async { killServerCount += 1 }
    func killServerSync() { killServerCount += 1 }
    func getConnectedEndpoints() async -> [Endpoint] {
        readySerials.compactMap { Endpoint(address: $0) }
    }
    func trackDevices(onChange: @escaping @Sendable ([Endpoint]) -> Void) -> Task<Void, Never> { Task {} }
    func isServerRunning() async -> Bool { serverRunning }
    func listDevices() async -> [AdbDevice] { devicesToList }
    func hardwareIdentifier(serial: String) async -> String? { hardwareIds[serial] }
    func isPackageInstalled(_ package: String, serial: String) async -> Bool {
        installedPackages.contains(package)
    }
    func installApp(atPath path: String, serial: String) async throws -> String {
        installedPaths.append((path, serial))
        if let installError { throw installError }
        return "Success"
    }
    func uninstallApp(_ package: String, serial: String) async throws -> String {
        uninstalledPackages.append((package, serial))
        if let uninstallError { throw uninstallError }
        return "Success"
    }

    func push(local: String, remote: String, serial: String) async throws -> String { "pushed" }
    func reverse(remote: String, localPort: Int, serial: String) async throws -> String { "" }
    func removeReverse(remote: String, serial: String) async throws -> String { "" }

    func shell(_ command: [String], serial: String) async throws -> String {
        shellCommands.append(command)
        if let err = shellErrorForCommand?(command) { throw err }
        return shellOutputs[command.joined(separator: " ")] ?? shellFallbackOutput
    }

    var screenshotResult: Result<Data, Error> = .success(Data())
    private(set) var screenshotSerials: [String] = []

    func screenshot(serial: String) async throws -> Data {
        screenshotSerials.append(serial)
        return try screenshotResult.get()
    }
}

final class AdbSetupTests: XCTestCase {
    func testInstalledVersionCodeViaShell() async {
        let adb = MockAdbRunner()
        adb.shellOutputs["dumpsys package com.example.app"] =
            "    versionCode=123 minSdk=26 targetSdk=35\n    installerVersionCode=99"
        let have = await adb.installedVersionCode("com.example.app", serial: "s1")
        XCTAssertEqual(have, 123)
        let absent = await adb.installedVersionCode("com.absent.app", serial: "s1")
        XCTAssertNil(absent)
    }

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "in.sj010.adbble.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func saveSetupIdentity(_ identity: String, serial: String, defaults: UserDefaults) {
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

        XCTAssertTrue(AppModel.isPhoneUpdateNeeded(phoneVersionCode: 49, phoneBuild: "abcd1234", bundledVersionCode: 50, bundledBuild: "abcd1234"))
        XCTAssertTrue(AppModel.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: nil, bundledVersionCode: 50, bundledBuild: "32c6586a"))
        XCTAssertTrue(AppModel.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: "deadbeef", bundledVersionCode: 50, bundledBuild: "32c6586a"))
        XCTAssertFalse(AppModel.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: "32c6586a", bundledVersionCode: 50, bundledBuild: "32c6586a"))
        XCTAssertFalse(AppModel.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: "deadbeef", bundledVersionCode: 50, bundledBuild: nil))
    }

    @MainActor
    func testPhoneThemePersistsAcrossModelLaunches() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertNil(first.phoneTheme)

        let expected = PhoneTheme(primary: 0x6750A4, primaryDark: 0xD0BCFF, secondary: 0x625B71)
        first.applyTelemetry(DeviceTelemetry(
            batteryPct: 80,
            isCharging: false,
            ringerMode: .normal,
            notificationCount: 0,
            theme: expected
        ))
        XCTAssertEqual(first.phoneTheme, expected)

        let relaunched = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertEqual(relaunched.phoneTheme, expected)
    }

    @MainActor
    func testPhoneDndFilterFromTelemetry() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertFalse(model.isPhoneDndOn)

        // PRIORITY (2), NONE (3), and ALARMS (4) are DND on; ALL (1) is off.
        for filter in [2, 3, 4] {
            model.applyTelemetry(DeviceTelemetry(
                batteryPct: 80, isCharging: false, ringerMode: .normal,
                dndFilter: filter, notificationCount: 0
            ))
            XCTAssertEqual(model.phoneDndFilter, filter)
            XCTAssertTrue(model.isPhoneDndOn)
        }
        model.applyTelemetry(DeviceTelemetry(
            batteryPct: 80, isCharging: false, ringerMode: .normal,
            dndFilter: 1, notificationCount: 0
        ))
        XCTAssertFalse(model.isPhoneDndOn)
    }

    @MainActor
    func testMirrorHoverFocusDefaultsTrueAndPersistsToggle() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertTrue(model.isMirrorHoverFocusEnabled)

        model.isMirrorHoverFocusEnabled = false
        let relaunched = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertFalse(relaunched.isMirrorHoverFocusEnabled)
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
        model.autoConnect = false
        model.isGattConnected = true
        model.endpoint = Endpoint(ip: "192.168.1.80", port: 41929)

        model.adbConnect()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(model.isAdbConnected)
        XCTAssertFalse(model.isProbing)
        XCTAssertEqual(model.endpoint?.port, 0)
        XCTAssertEqual(model.errorText, "Wireless ADB refused the connection")

        model.adbDisconnect()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertGreaterThanOrEqual(adb.killServerCount, 1)
        XCTAssertNil(model.errorText)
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

    private func tempAPK() -> (url: URL, cleanup: () -> Void) {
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

        let outcome = await coordinator.runCLI(intent: .addPhone, preferences: .init(), confirm: false)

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

    @MainActor
    func testHeadlessSetupAlreadySetupUpdateAndReinstall() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let apk = tempAPK()
        defer { apk.cleanup() }
        saveSetupIdentity("OP8T-HW-1", serial: "USB123", defaults: defaults)
        let adb = MockAdbRunner()
        adb.devicesToList = [AdbDevice(serial: "USB123", model: "KB2001", state: "device")]
        adb.hardwareIds["USB123"] = "OP8T-HW-1"
        let coordinator = SetupCoordinator(adb: adb, defaults: defaults)
        coordinator.apkPath = apk.url.path
        coordinator.apkVerifier = { _ in true }

        let add = await coordinator.runCLI(intent: .addPhone, preferences: .init(), confirm: false)
        XCTAssertEqual(add.code, "already_setup")
        XCTAssertTrue(add.next.contains { $0.contains("--intent update") })
        XCTAssertTrue(adb.installedPaths.isEmpty)

        let update = await coordinator.runCLI(intent: .update, preferences: .init(), confirm: false)
        XCTAssertTrue(update.ok, update.message)
        XCTAssertEqual(update.result?.intent, "update")
        XCTAssertEqual(adb.installedPaths.count, 1)
        XCTAssertTrue(adb.uninstalledPackages.isEmpty)

        let refused = await coordinator.runCLI(intent: .reinstall, preferences: .init(), confirm: false)
        XCTAssertEqual(refused.code, "confirmation_required")
        XCTAssertEqual(adb.installedPaths.count, 1)

        let reinstall = await coordinator.runCLI(intent: .reinstall, preferences: .init(), confirm: true)
        XCTAssertTrue(reinstall.ok, reinstall.message)
        XCTAssertEqual(reinstall.result?.intent, "reinstall")
        XCTAssertEqual(adb.uninstalledPackages.count, 1)
        XCTAssertEqual(adb.installedPaths.count, 2)
    }

    @MainActor
    func testHeadlessSetupSignatureAndAPKFailures() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let apk = tempAPK()
        defer { apk.cleanup() }
        let adb = MockAdbRunner()
        adb.devicesToList = [AdbDevice(serial: "USB123", model: "KB2001", state: "device")]
        let coordinator = SetupCoordinator(adb: adb, defaults: defaults)

        coordinator.apkPath = nil
        let missing = await coordinator.runCLI(intent: .addPhone, preferences: .init(), confirm: false)
        XCTAssertEqual(missing.code, "apk_missing")

        coordinator.apkPath = apk.url.path
        coordinator.apkVerifier = { _ in false }
        let bad = await coordinator.runCLI(intent: .addPhone, preferences: .init(), confirm: false)
        XCTAssertEqual(bad.code, "bad_signature")
        XCTAssertTrue(adb.installedPaths.isEmpty)

        coordinator.apkVerifier = { _ in true }
        adb.installError = NSError(
            domain: "test", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: signatures do not match]"]
        )
        let mismatch = await coordinator.runCLI(intent: .addPhone, preferences: .init(), confirm: false)
        XCTAssertEqual(mismatch.code, "signature_mismatch")
        XCTAssertTrue(mismatch.next.contains { $0.contains("--intent reinstall --yes") })

        adb.installError = NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "device offline"])
        let failed = await coordinator.runCLI(intent: .addPhone, preferences: .init(), confirm: false)
        XCTAssertEqual(failed.code, "install_failed")
    }

    @MainActor
    func testHeadlessSetupPairConnectAndPreferenceFlags() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let apk = tempAPK()
        defer { apk.cleanup() }
        let adb = MockAdbRunner()
        adb.devicesToList = [AdbDevice(serial: "192.168.1.80:37000", model: "KB2001", state: "device")]
        let coordinator = SetupCoordinator(adb: adb, defaults: defaults)
        coordinator.apkPath = apk.url.path
        coordinator.apkVerifier = { _ in true }
        let prefs = SetupCoordinator.PhonePreferences(
            suppressCopiedPopup: false,
            notificationAccess: false,
            batteryWhitelist: false,
            pinQuickTile: false
        )

        let outcome = await coordinator.runCLI(
            intent: .addPhone,
            pairAddress: "192.168.1.80:37001",
            pairCode: "123456",
            connectAddress: "192.168.1.80:37000",
            preferences: prefs,
            confirm: false
        )

        XCTAssertTrue(outcome.ok, outcome.message)
        XCTAssertEqual(adb.pairCalls.count, 1)
        XCTAssertEqual(adb.pairCalls.first?.address, "192.168.1.80:37001")
        XCTAssertEqual(adb.pairCalls.first?.code, "123456")
        XCTAssertEqual(adb.connectedAddresses, ["192.168.1.80:37000"])
        XCTAssertEqual(outcome.result?.preferences.values.filter { $0 == "skipped" }.count, 4)
        XCTAssertFalse(adb.shellCommands.contains { $0.contains("allow_listener") })

        adb.pairError = NSError(domain: "test", code: 3, userInfo: [NSLocalizedDescriptionKey: "wrong code"])
        let pairFailed = await coordinator.runCLI(
            intent: .addPhone,
            pairAddress: "192.168.1.80:37001",
            pairCode: "000000",
            preferences: .init(),
            confirm: false
        )
        XCTAssertEqual(pairFailed.code, "pair_failed")

        adb.pairError = nil
        adb.connectError = NSError(domain: "test", code: 4, userInfo: [NSLocalizedDescriptionKey: "refused"])
        let connectFailed = await coordinator.runCLI(
            intent: .addPhone,
            connectAddress: "192.168.1.80:37000",
            preferences: .init(),
            confirm: false
        )
        XCTAssertEqual(connectFailed.code, "connect_failed")
    }

    @MainActor
    func testShizukuSetupInstallsForkAndStarts() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let apk = tempAPK()
        defer { apk.cleanup() }
        let adb = MockAdbRunner()
        adb.devicesToList = [AdbDevice(serial: "USB123", model: "KB2001", state: "device")]
        adb.shellOutputs[ShizukuInstaller.startScript] = "info: starting server...\ninfo: shizuku_starter exit with 0"
        let coordinator = SetupCoordinator(adb: adb, defaults: defaults)
        coordinator.shizukuDownloader = {
            ShizukuInstaller.Download(path: apk.url.path, version: "v13.7.0-thedjchi")
        }

        let outcome = await coordinator.runShizukuSetup()

        XCTAssertTrue(outcome.ok, outcome.message)
        XCTAssertEqual(outcome.result?.installed, true)
        XCTAssertEqual(outcome.result?.alreadyInstalled, false)
        XCTAssertEqual(outcome.result?.started, true)
        XCTAssertEqual(outcome.result?.version, "v13.7.0-thedjchi")
        XCTAssertEqual(adb.installedPaths.count, 1)
        XCTAssertEqual(adb.installedPaths.first?.serial, "USB123")
        XCTAssertTrue(adb.shellCommands.contains { $0.contains("pm") && $0.contains("grant") })
        XCTAssertTrue(adb.shellCommands.contains { $0 == [ShizukuInstaller.startScript] })
    }

    @MainActor
    func testShizukuSetupKeepsExistingAndGuidesManualStart() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let adb = MockAdbRunner()
        adb.devicesToList = [AdbDevice(serial: "USB123", model: "KB2001", state: "device")]
        adb.installedPackages = [ShizukuInstaller.package]
        let coordinator = SetupCoordinator(adb: adb, defaults: defaults)
        coordinator.shizukuDownloader = {
            XCTFail("must not download when Shizuku is already installed")
            throw ShizukuInstaller.InstallError.downloadFailed
        }

        let candidate = await coordinator.runShizukuSetup()
        XCTAssertTrue(candidate.ok, candidate.message)
        XCTAssertEqual(candidate.result?.alreadyInstalled, true)
        XCTAssertEqual(candidate.result?.started, false)
        XCTAssertTrue(candidate.next.contains { $0.contains("Open Shizuku") })
        XCTAssertTrue(adb.installedPaths.isEmpty)

        adb.shellOutputs[ShizukuInstaller.startScript] = "info: shizuku_starter exit with 0"
        let running = await coordinator.runShizukuSetup()
        XCTAssertEqual(running.result?.started, true)
        XCTAssertTrue(running.next.contains { $0.contains("allow AdbBle") })
    }

    @MainActor
    func testShizukuSetupGuidanceForDownloadAndMissingPhone() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let adb = MockAdbRunner()
        let coordinator = SetupCoordinator(adb: adb, defaults: defaults)

        let none = await coordinator.runShizukuSetup()
        XCTAssertEqual(none.code, "no_device")
        XCTAssertTrue(none.next.contains { $0.contains("Connect") })

        adb.devicesToList = [AdbDevice(serial: "USB123", model: "KB2001", state: "unauthorized")]
        let unauthorized = await coordinator.runShizukuSetup()
        XCTAssertEqual(unauthorized.code, "device_unauthorized")

        adb.devicesToList = [AdbDevice(serial: "USB123", model: "KB2001", state: "device")]
        coordinator.shizukuDownloader = {
            throw ShizukuInstaller.InstallError.downloadFailed
        }
        let download = await coordinator.runShizukuSetup()
        XCTAssertEqual(download.code, "shizuku_download_failed")
        XCTAssertTrue(download.next.contains { $0.contains("thedjchi/Shizuku") })
    }

    @MainActor
    func testHeadlessSetupWithShizukuInstallsBothApps() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let apk = tempAPK()
        defer { apk.cleanup() }
        let adb = MockAdbRunner()
        adb.devicesToList = [AdbDevice(serial: "USB123", model: "KB2001", state: "device")]
        adb.shellOutputs[ShizukuInstaller.startScript] = "info: shizuku_starter exit with 0"
        let coordinator = SetupCoordinator(adb: adb, defaults: defaults)
        coordinator.apkPath = apk.url.path
        coordinator.apkVerifier = { _ in true }
        coordinator.shizukuDownloader = {
            ShizukuInstaller.Download(path: apk.url.path, version: "v13.7.0-thedjchi")
        }

        let outcome = await coordinator.runCLI(
            intent: .addPhone, preferences: .init(), confirm: false, withShizuku: true)

        XCTAssertTrue(outcome.ok, outcome.message)
        XCTAssertEqual(outcome.result?.shizuku?.installed, true)
        XCTAssertEqual(outcome.result?.shizuku?.started, true)
        XCTAssertEqual(outcome.result?.shizuku?.version, "v13.7.0-thedjchi")
        XCTAssertEqual(adb.installedPaths.count, 2)
        XCTAssertEqual(Set(adb.installedPaths.map(\.path)), [apk.url.path])
    }

    @MainActor
    func testOnDemandAdbReusesExternalMatchingIpAndDoesNotKillServerOnFailure() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        saveSetupIdentity("426bf558", serial: "192.168.1.80:39959", defaults: defaults)
        let adb = MockAdbRunner()
        adb.serverRunning = true
        adb.readySerials = ["192.168.1.80:39959"]
        adb.hardwareIds["192.168.1.80:39959"] = "426bf558"
        adb.devicesToList = [
            AdbDevice(serial: "192.168.1.99:5555", model: "Other", state: "device"),
            AdbDevice(serial: "192.168.1.80:39959", model: "KB2001", state: "device"),
        ]
        let model = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: tempCacheURL())
        model.adbPortBleTimeout = 0.2 // no radio in CI: fail the GATT waits fast, don't burn 8s each
        model.autoConnect = false
        model.isGattConnected = true
        model.endpoint = Endpoint(ip: "192.168.1.80", port: 0)

        var usedSerial: String?
        try? await model.runOnDemandAdb(label: "test update") { serial in
            usedSerial = serial
        }

        XCTAssertEqual(usedSerial, "192.168.1.80:39959")
        XCTAssertEqual(adb.killServerCount, 0)
        XCTAssertTrue(model.isAdbConnected)
        XCTAssertEqual(model.endpoint, Endpoint(ip: "192.168.1.80", port: 39959))
        XCTAssertEqual(model.adbNextAction, .disconnect)

        model.adbDisconnect()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(model.isAdbConnected)

        // When no matching IP is connected and BLE CB04 fails before touching adb,
        // on-demand ADB must throw without killing the user's adb server.
        adb.readySerials = []
        adb.devicesToList = [
            AdbDevice(serial: "192.168.1.99:5555", model: "Other", state: "device"),
        ]
        do {
            try await model.runOnDemandAdb(label: "test update") { _ in
                XCTFail("Task should not run without a matching device")
            }
            XCTFail("Expected on-demand ADB to throw when phone link fails")
        } catch {
            XCTAssertEqual(adb.killServerCount, 0) // Other device 192.168.1.99:5555 stays attached
        }
    }

    @MainActor
    func testRefreshAdbVerifiesSetupIdentityForBluetoothIp() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        saveSetupIdentity("426bf558", serial: "192.168.1.80:42131", defaults: defaults)
        let adb = MockAdbRunner()
        adb.serverRunning = true
        adb.readySerials = ["192.168.1.99:5555", "192.168.1.80:42131"]
        adb.hardwareIds["192.168.1.80:42131"] = "426bf558"
        adb.devicesToList = [
            AdbDevice(serial: "192.168.1.99:5555", model: "Other", state: "device"),
            AdbDevice(serial: "192.168.1.80:42131", model: "KB2001", state: "device"),
        ]
        let model = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: tempCacheURL())
        model.autoConnect = false
        model.isGattConnected = true
        model.handleAdbState(.shizukuNoPermission, wifiIp: "192.168.1.80")
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(model.isAdbConnected)
        XCTAssertEqual(model.endpoint, Endpoint(ip: "192.168.1.80", port: 42131))
        XCTAssertEqual(model.adbNextAction, .disconnect)

        let mismatchModel = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: tempCacheURL())
        mismatchModel.autoConnect = false
        mismatchModel.isGattConnected = true
        mismatchModel.endpoint = Endpoint(ip: "192.168.1.80", port: 0)
        adb.hardwareIds["192.168.1.80:42131"] = "different-phone"
        let rejected = await mismatchModel.syncExternalAdbConnection(startDaemonIfNeeded: false)
        XCTAssertFalse(rejected)
        XCTAssertFalse(mismatchModel.isAdbConnected)
        adb.hardwareIds["192.168.1.80:42131"] = "426bf558"

        // Tracked endpoints without this phone's IP must drop isAdbConnected
        // instead of adopting a different device's IP.
        model.handleTrackedAdbDevices([Endpoint(ip: "192.168.1.99", port: 5555)])
        XCTAssertFalse(model.isAdbConnected)
        XCTAssertEqual(model.endpoint, Endpoint(ip: "192.168.1.80", port: 0))

        // Refresh adopts matching device even when Shizuku is unpermitted.
        model.refreshAdb()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(model.isAdbConnected)
        XCTAssertFalse(model.isAdbRefreshing)
        XCTAssertEqual(model.endpoint, Endpoint(ip: "192.168.1.80", port: 42131))

        // Different IP on Mac must never be adopted.
        let model2 = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: tempCacheURL())
        model2.autoConnect = false
        model2.isGattConnected = true
        adb.devicesToList = [
            AdbDevice(serial: "192.168.1.99:5555", model: "Other", state: "device"),
            AdbDevice(serial: "USB123", model: "Phone", state: "device"),
        ]
        model2.handleAdbState(.shizukuNoPermission, wifiIp: "192.168.1.80")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(model2.isAdbConnected)
        XCTAssertEqual(adb.killServerCount, 0)

        let noPermPayload: [UInt8] = [0x05, 0x00, 0x00, 192, 168, 1, 80]
        XCTAssertEqual(AdbState(controlPayload: Data(noPermPayload)), .shizukuNoPermission)
        XCTAssertEqual(AdbState.wifiIp(controlPayload: Data(noPermPayload)), "192.168.1.80")
    }

    private func tempCacheURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("adb-endpoint-\(UUID().uuidString).json")
    }

    func testAdbEndpointCacheRoundTrip() {
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertNil(AdbEndpointCache.load(from: url))
        let endpoint = Endpoint(ip: "192.168.1.80", port: 41929)
        AdbEndpointCache.save(endpoint, to: url)
        XCTAssertEqual(AdbEndpointCache.load(from: url), endpoint)
        // A portless discovery must never overwrite the cached endpoint.
        AdbEndpointCache.save(Endpoint(ip: "192.168.1.80", port: 0), to: url)
        XCTAssertEqual(AdbEndpointCache.load(from: url), endpoint)
    }

    @MainActor
    func testCachedAdbEndpointConnectsWithoutFetch() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }
        AdbEndpointCache.save(Endpoint(ip: "192.168.1.80", port: 41929), to: url)

        let adb = MockAdbRunner()
        adb.readySerials = ["192.168.1.80:41929"]
        let model = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: url)
        model.autoConnect = false
        model.isGattConnected = true
        model.endpoint = Endpoint(ip: "192.168.1.80", port: 0)

        XCTAssertEqual(model.adbNextAction, .connect)
        model.adbConnect()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(model.isAdbConnected)
        XCTAssertEqual(adb.connectedAddresses, ["192.168.1.80:41929"])
    }

    @MainActor
    func testCachedAdbEndpointFailureFetchesFreshPort() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }
        AdbEndpointCache.save(Endpoint(ip: "192.168.1.80", port: 41929), to: url)

        let adb = MockAdbRunner()
        adb.connectError = AdbRunner.AdbError.failed("connection refused")
        let model = AppModel(adb: adb, defaults: defaults, startsControlServer: false, adbEndpointCacheURL: url)
        model.autoConnect = false
        model.isGattConnected = true
        model.endpoint = Endpoint(ip: "192.168.1.80", port: 0)

        model.adbConnect()
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Cached value was tried first, then the flow fell back to fetching
        // and connecting in the same step (connectAfter: true). Check logs
        // rather than `isAdbConnecting`, which settles back to false on CI
        // runners that lack Bluetooth hardware.
        XCTAssertEqual(adb.connectedAddresses, ["192.168.1.80:41929"])
        XCTAssertTrue(model.logs.contains { $0.text.contains("fetching IP & port from phone") })
        XCTAssertTrue(model.logs.contains { $0.text.contains("requesting ADB from Android") })
        XCTAssertFalse(model.isAdbFetching)
        XCTAssertEqual(model.endpoint?.port, 0)
    }

    @MainActor
    func testCachedAdbEndpointIgnoredWhenPhoneIpDiffers() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }
        AdbEndpointCache.save(Endpoint(ip: "192.168.1.80", port: 41929), to: url)

        let model = AppModel(defaults: defaults, startsControlServer: false, adbEndpointCacheURL: url)
        model.endpoint = Endpoint(ip: "10.0.0.5", port: 0)

        XCTAssertNil(model.usableCachedAdbEndpoint)
        XCTAssertNotEqual(model.adbNextAction, .connect)
    }

    @MainActor
    func testWebLinkOfferIsNotLocalStoppableStream() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let model = AppModel(adb: MockAdbRunner(), defaults: defaults, startsControlServer: false, adbEndpointCacheURL: url)
        model.isGattConnected = true

        let offered = model.startWebLink(
            url: URL(string: "https://www.youtube.com/watch?v=abc")!,
            title: "Video",
            posSec: 0,
            auto: false
        )
        XCTAssertTrue(offered)
        XCTAssertNotNil(model.activeStreamName)
        XCTAssertFalse(model.activeStreamIsLocal)
        XCTAssertFalse(model.isLocalStreamActive)

        model.activeStreamIsLocal = true
        XCTAssertTrue(model.isLocalStreamActive)

        // Explicit posSec must win over mirror position.
        model.lastMediaInfo = MediaRemoteSource.Info(
            title: "Video", artist: "", playing: true, posSec: 45, durSec: 200)
        XCTAssertTrue(model.startWebLink(
            url: URL(string: "https://www.youtube.com/watch?v=abc")!,
            title: "Video", posSec: 120, auto: false))
        XCTAssertTrue(model.logs.last?.text.contains("pos=120") ?? false)

        // Call titles are excluded from stream offers.
        XCTAssertTrue(LocalMediaWatcher.isCallTitle("Zoom Meeting"))
        XCTAssertFalse(LocalMediaWatcher.isCallTitle("The Gulf Wars"))

        model.stopStream(sendCancel: false)
        XCTAssertFalse(model.isLocalStreamActive)
        XCTAssertNil(model.activeStreamName)
    }

    @MainActor
    func testAutoOfferCancelIsTitleGated() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(adb: MockAdbRunner(), defaults: defaults, startsControlServer: false)
        model.isGattConnected = true
        XCTAssertTrue(model.startWebLink(
            url: URL(string: "https://www.youtube.com/watch?v=abc")!,
            title: "The Gulf Wars [No AI]", posSec: 30, auto: true))
        // Other-source resume must not kill this offer.
        model.cancelAutoStreamOffer(matching: MediaRemoteSource.Info(
            title: "Some Other Video", artist: "Other", playing: true, posSec: 0, durSec: 0))
        XCTAssertNotNil(model.activeStreamName)
        // The offered media itself resuming withdraws it.
        model.cancelAutoStreamOffer(matching: MediaRemoteSource.Info(
            title: "The Gulf Wars [No AI] - YouTube", artist: "Historically", playing: true, posSec: 0, durSec: 0))
        XCTAssertNil(model.activeStreamName)
        // MR split title/artist (Cinejoy shape): episode title alone misses
        // the tab name, artist rescues the cancel.
        XCTAssertTrue(model.startWebLink(
            url: URL(string: "https://cinejoy.pk/watch/tv/1/1/1")!,
            title: "Supernatural S1:E2 - Cinejoy", posSec: 80, auto: true))
        model.cancelAutoStreamOffer(matching: MediaRemoteSource.Info(
            title: "S1 E2 – Wendigo", artist: "Supernatural", playing: true, posSec: 81, durSec: 2595))
        XCTAssertNil(model.activeStreamName)
    }

    @MainActor
    func testWebOfferCooldownWindow() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(adb: MockAdbRunner(), defaults: defaults, startsControlServer: false)
        model.isGattConnected = true
        let url = URL(string: "https://www.youtube.com/watch?v=abc")!
        XCTAssertTrue(model.startWebLink(url: url, title: "Video", posSec: 0, auto: true))
        model.stopStream(sendCancel: false)
        // Immediate re-offer of same URL within cooldown is suppressed...
        XCTAssertFalse(model.startWebLink(url: url, title: "Video", posSec: 0, auto: true))
        // ...but after the window it offers again.
        model.lastWebOfferAt = Date().addingTimeInterval(-16)
        XCTAssertTrue(model.startWebLink(url: url, title: "Video", posSec: 0, auto: true))
    }

    func testMatchesPreferredCinejoyArtistRescue() {
        // MR splits episode into title, series into artist; tab carries series.
        XCTAssertTrue(LocalMediaWatcher.matchesPreferred(
            tabTitle: "The Wonderfully Weird World of Gumball S1:E1 - Cinejoy",
            title: "S1 E1 – The Burger", artist: "The Wonderfully Weird World of Gumball"))
        XCTAssertTrue(LocalMediaWatcher.matchesPreferred(
            tabTitle: "The Gulf Wars [No AI]",
            title: "The Gulf Wars [No AI] - YouTube", artist: "Historically"))
        XCTAssertFalse(LocalMediaWatcher.matchesPreferred(
            tabTitle: "Local News - Example", title: "S1 E1 – The Burger", artist: "The Wonderfully Weird World of Gumball"))
        XCTAssertFalse(LocalMediaWatcher.matchesPreferred(
            tabTitle: "Anything", title: nil, artist: nil))
    }

    func testExtraBrowserConfigAddsAppleScriptTab() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["com.example.xyz:XYZ Browser", "", ":"], forKey: LocalMediaWatcher.extraBrowsersKey)
        let extra = LocalMediaWatcher.configuredBrowsers(defaults: defaults)
        XCTAssertEqual(extra.count, 1)
        XCTAssertEqual(extra.first?.bundleID, "com.example.xyz")
        XCTAssertEqual(extra.first?.script,
            "tell application \"XYZ Browser\" to return {URL of active tab of front window, title of active tab of front window}")
    }

    func testStreamTitlesMatchAcrossSuffixes() {
        XCTAssertTrue(LocalMediaWatcher.titlesMatch(
            "Why the Internet is Dying. - YouTube",
            "Why the Internet is Dying."
        ))
        XCTAssertTrue(LocalMediaWatcher.titlesMatch("Movie.mkv", "Movie"))
        XCTAssertFalse(LocalMediaWatcher.titlesMatch("Other video - YouTube", "Why the Internet is Dying."))
        XCTAssertFalse(LocalMediaWatcher.titlesMatch("", "Why the Internet is Dying."))
        XCTAssertFalse(LocalMediaWatcher.titlesMatch("Up", "Up in Smoke"))
        XCTAssertTrue(LocalMediaWatcher.titlesMatch("Up", "Up"))
    }

    @MainActor
    func testMacMediaMirrorDefaultsOff() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = AppModel(defaults: defaults, startsControlServer: false)
        XCTAssertFalse(model.isMacMediaMirrorEnabled)
    }

    func testSettingsMenuItemUsesCommandComma() {
        let menu = AppDelegate.makeMainMenu()
        let items = menu.items.flatMap { [$0] + ($0.submenu?.items ?? []) }
        let settings = items.first { $0.title == "Settings…" }
        XCTAssertNotNil(settings)
        XCTAssertEqual(settings?.keyEquivalent, ",")
        XCTAssertTrue(settings?.keyEquivalentModifierMask.contains(.command) ?? false)
    }
}
