import XCTest
@testable import AdbBle

extension AdbSetupTests {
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
        model.device.adbPortBleTimeout = 0.2 // no radio in CI: fail the GATT waits fast, don't burn 8s each
        model.settings.autoConnect = false
        model.link.isGattConnected = true
        model.settings.endpoint = Endpoint(ip: "192.168.1.80", port: 0)

        var usedSerial: String?
        try? await model.onDemand.runOnDemandAdb(label: "test update") { serial in
            usedSerial = serial
        }

        XCTAssertEqual(usedSerial, "192.168.1.80:39959")
        XCTAssertEqual(adb.killServerCount, 0)
        XCTAssertTrue(model.device.isAdbConnected)
        XCTAssertEqual(model.settings.endpoint, Endpoint(ip: "192.168.1.80", port: 39959))
        XCTAssertEqual(model.device.adbNextAction, .disconnect)

        model.device.adbDisconnect()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(model.device.isAdbConnected)

        // When no matching IP is connected and BLE CB04 fails before touching adb,
        // on-demand ADB must throw without killing the user's adb server.
        adb.readySerials = []
        adb.devicesToList = [
            AdbDevice(serial: "192.168.1.99:5555", model: "Other", state: "device"),
        ]
        do {
            try await model.onDemand.runOnDemandAdb(label: "test update") { _ in
                XCTFail("Task should not run without a matching device")
            }
            XCTFail("Expected on-demand ADB to throw when phone link fails")
        } catch {
            XCTAssertEqual(adb.killServerCount, 0) // Other device 192.168.1.99:5555 stays attached
        }
    }

}
