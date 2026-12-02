import XCTest
@testable import AdbBle

private final class MockAdbRunner: AdbRunning {
    var hasExecutable = true
    var devicesToList: [AdbDevice] = []
    var hardwareIds: [String: String] = [:]
    var connectError: Error?
    var readySerials: Set<String> = []
    var installedPackages: Set<String> = []
    var shellOutputs: [String: String] = [:]
    var shellErrorForCommand: ((_ cmd: [String]) -> Error?)?

    private(set) var shellCommands: [[String]] = []
    private(set) var disconnectedEndpoints: [Endpoint] = []
    private(set) var killServerCount = 0

    func pair(endpoint: Endpoint, code: String) async throws -> String { "Successfully paired" }

    func connect(to endpoint: Endpoint) async throws -> String {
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
    func getConnectedEndpoints() async -> [Endpoint] { [] }
    func trackDevices(onChange: @escaping @Sendable ([Endpoint]) -> Void) -> Task<Void, Never> { Task {} }
    func listDevices() async -> [AdbDevice] { devicesToList }
    func hardwareIdentifier(serial: String) async -> String? { hardwareIds[serial] }
    func isPackageInstalled(_ package: String, serial: String) async -> Bool {
        installedPackages.contains(package)
    }
    func installApp(atPath path: String, serial: String) async throws -> String { "Success" }
    func uninstallApp(_ package: String, serial: String) async throws -> String { "Success" }

    func shell(_ command: [String], serial: String) async throws -> String {
        shellCommands.append(command)
        if let err = shellErrorForCommand?(command) { throw err }
        return shellOutputs[command.joined(separator: " ")] ?? ""
    }
}

final class AdbSetupTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "in.sj010.adbble.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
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
            "nc": 2,
            "name": "OnePlus 8T",
            "scr": true,
            "vc": 50,
            "ver": "0.0.50",
            "bld": "32c6586a",
            "perm": ["bt": true, "shizuku": false] as [String: Any],
        ] as [String: Any])
        let telemetry = DeviceTelemetry(cborData: cbor)
        XCTAssertEqual(telemetry?.appVersionCode, 50)
        XCTAssertEqual(telemetry?.appVersionName, "0.0.50")
        XCTAssertEqual(telemetry?.appBuild, "32c6586a")
        XCTAssertEqual(telemetry?.permissions, ["bt": true, "shizuku": false])
        XCTAssertEqual(telemetry?.ringerMode, .vibrate)

        XCTAssertTrue(AppModel.isPhoneUpdateNeeded(phoneVersionCode: 49, phoneBuild: "abcd1234", bundledVersionCode: 50, bundledBuild: "abcd1234"))
        XCTAssertTrue(AppModel.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: nil, bundledVersionCode: 50, bundledBuild: "32c6586a"))
        XCTAssertTrue(AppModel.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: "deadbeef", bundledVersionCode: 50, bundledBuild: "32c6586a"))
        XCTAssertFalse(AppModel.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: "32c6586a", bundledVersionCode: 50, bundledBuild: "32c6586a"))
        XCTAssertFalse(AppModel.isPhoneUpdateNeeded(phoneVersionCode: 50, phoneBuild: "deadbeef", bundledVersionCode: 50, bundledBuild: nil))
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
        let model = AppModel(adb: adb, defaults: defaults)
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
        let adb = MockAdbRunner()
        adb.shellErrorForCommand = nil
        let scriptOutput = "FAIL:POST_NOTIFICATIONS\nFAIL:Usage access\n"
        // Match any single batched script command.
        final class ScriptMock: AdbRunning {
            var hasExecutable = true
            let out: String
            private(set) var callCount = 0
            private(set) var lastScript = ""
            init(_ out: String) { self.out = out }
            func pair(endpoint: Endpoint, code: String) async throws -> String { "" }
            func connect(to endpoint: Endpoint) async throws -> String { "" }
            func disconnect(_ endpoint: Endpoint) async throws -> String { "" }
            func isReady(serial: String) async -> Bool { true }
            func killServer() async {}
            func killServerSync() {}
            func getConnectedEndpoints() async -> [Endpoint] { [] }
            func trackDevices(onChange: @escaping @Sendable ([Endpoint]) -> Void) -> Task<Void, Never> { Task {} }
            func listDevices() async -> [AdbDevice] { [] }
            func hardwareIdentifier(serial: String) async -> String? { nil }
            func isPackageInstalled(_ package: String, serial: String) async -> Bool { true }
            func installApp(atPath path: String, serial: String) async throws -> String { "" }
            func uninstallApp(_ package: String, serial: String) async throws -> String { "" }
            func shell(_ command: [String], serial: String) async throws -> String {
                callCount += 1
                lastScript = command.joined(separator: " ")
                return out
            }
        }
        let mock = ScriptMock(scriptOutput)
        let failures = await mock.grantAppAccess(serial: "192.168.1.80:40477")
        XCTAssertEqual(mock.callCount, 1)
        XCTAssertTrue(mock.lastScript.contains("fast_advertise true"))
        XCTAssertEqual(failures, ["POST_NOTIFICATIONS", "Usage access"])
        _ = adb
    }
}
