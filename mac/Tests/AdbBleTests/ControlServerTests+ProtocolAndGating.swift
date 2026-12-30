@testable import AdbBle
import AdbBleControl
import Darwin
import XCTest

extension ControlServerTests {
    func testControlServerRoundTripAndPermissions() throws {
        let server = ControlServer { request, _ in
            .success(id: request.id, method: request.method, result: [
                "echo": .string(request.method)
            ])
        }
        server.start()
        defer { server.stop() }

        let sockPath = ControlSocketConfig.socketURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))

        let attrs = try FileManager.default.attributesOfItem(atPath: sockPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: ControlSocketConfig.directoryURL.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        let fd = ControlSocket.connect(path: sockPath)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }

        var reqData = try JSONEncoder().encode(ControlRequest(id: "t1", method: "status"))
        reqData.append(0x0A)
        XCTAssertTrue(ControlSocket.writeAll(fd: fd, data: reqData))

        let line = ControlSocket.readLine(fd: fd, maxBytes: ControlSocketConfig.maxPayloadBytes)
        let response = try JSONDecoder().decode(ControlResponse.self, from: line)

        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.id, "t1")
        XCTAssertEqual(response.result?["echo"]?.stringValue, "status")

        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sockPath))
    }

    /// Additive envelope: absent result/error/next stay absent (no nulls),
    /// so pre-existing consumers never see a shape change.
    func testControlResponseEnvelopeOmitsAbsentFields() throws {
        let okJSON = try JSONEncoder().encode(ControlResponse.success(id: "1", method: "status", result: ["a": .int(1)]))
        let okObj = try XCTUnwrap(JSONSerialization.jsonObject(with: okJSON) as? [String: Any])
        XCTAssertNil(okObj["error"])
        XCTAssertNil(okObj["next"])
        XCTAssertNotNil(okObj["result"])

        let errJSON = try JSONEncoder().encode(ControlResponse.failure(id: "2", method: "status", code: "x", message: "m"))
        let errObj = try XCTUnwrap(JSONSerialization.jsonObject(with: errJSON) as? [String: Any])
        XCTAssertNil(errObj["result"])
        XCTAssertNotNil(errObj["error"])
        // Round-trip decode still works both ways.
        XCTAssertTrue(try JSONDecoder().decode(ControlResponse.self, from: okJSON).ok)
        XCTAssertFalse(try JSONDecoder().decode(ControlResponse.self, from: errJSON).ok)
    }

    /// Dry-run mount preview names headless mode + live state; dry-run
    /// files preview never wakes the phone server (no verdict w/o serving).
    @MainActor
    func testDryRunMountPreviewAndNoWakeFilesCheck() async {
        let suiteName = "ControlServerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(defaults: defaults)
        model.settings.aiAgentControlEnabled = true
        model.link.isGattConnected = true

        let mount = await model.control.handleControlRequest(
            ControlRequest(method: "mount", params: ["headless": .bool(true)], dryRun: true), caller: "test")
        XCTAssertTrue(mount.ok)
        XCTAssertEqual(mount.result?["headless"]?.boolValue, true)
        XCTAssertEqual(mount.result?["alreadyServing"]?.boolValue, false)
        XCTAssertNil(mount.result?["url"])

        let dl = await model.control.handleControlRequest(
            ControlRequest(method: "files.download", params: ["paths": .array([.string("/Nope.jpg")])], dryRun: true), caller: "test")
        XCTAssertTrue(dl.ok)
        XCTAssertNil(dl.result?["phoneExists"])
        XCTAssertTrue(dl.result?["phoneCheckError"]?.stringValue?.contains("does not wake") == true)
    }

    @MainActor
    func testSetupControlDescriptorConfirmationAndGuidance() async {
        let suiteName = "ControlServerTests-Setup-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let adb = MockAdbRunner()
        let model = AppModel(adb: adb, defaults: defaults, startsControlServer: false)
        defer { model.control.controlServer?.stop() }
        model.settings.aiAgentControlEnabled = true

        let descriptor = ControlCommandSchema.descriptor(for: "setup")
        XCTAssertEqual(descriptor?.mutating, true)
        XCTAssertEqual(descriptor?.destructive, false)
        XCTAssertEqual(descriptor?.requiresBle, false)
        XCTAssertEqual(descriptor?.params.first { $0.name == "intent" }?.enumValues, ["add", "update", "reinstall"])

        let dry = await model.control.handleControlRequest(
            ControlRequest(method: "setup", params: ["intent": .string("reinstall")], dryRun: true), caller: "test")
        XCTAssertTrue(dry.ok)
        XCTAssertEqual(dry.result?["requiresConfirmation"]?.boolValue, true)
        XCTAssertEqual(dry.result?["intent"]?.stringValue, "reinstall")
        XCTAssertTrue(adb.installedPaths.isEmpty)

        let unconfirmed = await model.control.handleControlRequest(
            ControlRequest(method: "setup", params: ["intent": .string("reinstall")]), caller: "test")
        XCTAssertFalse(unconfirmed.ok)
        XCTAssertEqual(unconfirmed.error?.code, "confirmation_required")
        XCTAssertFalse(unconfirmed.next?.isEmpty ?? true)
        XCTAssertTrue(adb.installedPaths.isEmpty)

        let noDevice = await model.control.handleControlRequest(ControlRequest(method: "setup"), caller: "test")
        XCTAssertFalse(noDevice.ok)
        XCTAssertEqual(noDevice.error?.code, "no_device")
        XCTAssertFalse(noDevice.next?.isEmpty ?? true)
        XCTAssertFalse(noDevice.error?.hint?.isEmpty ?? true)

        let pairOnly = await model.control.handleControlRequest(
            ControlRequest(method: "setup", params: ["pair": .string("192.168.1.80:37001")]), caller: "test")
        XCTAssertFalse(pairOnly.ok)
        XCTAssertEqual(pairOnly.error?.code, "invalid_params")

        let badConnect = await model.control.handleControlRequest(
            ControlRequest(method: "setup", params: ["connect": .string("not-an-address")]), caller: "test")
        XCTAssertFalse(badConnect.ok)
        XCTAssertEqual(badConnect.error?.code, "invalid_params")

        let apkURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("adbble-control-setup-\(UUID().uuidString).apk")
        FileManager.default.createFile(atPath: apkURL.path, contents: Data([0x50, 0x4B]))
        defer { try? FileManager.default.removeItem(at: apkURL) }
        model.setup.apkPath = apkURL.path
        model.setup.apkVerifier = { _ in true }
        adb.devicesToList = [AdbDevice(serial: "USB123", model: "KB2001", state: "device")]
        adb.hardwareIds["USB123"] = "HW-123"
        let success = await model.control.handleControlRequest(ControlRequest(method: "setup"), caller: "test")
        XCTAssertTrue(success.ok, success.error?.message ?? "")
        XCTAssertEqual(success.result?["completed"]?.boolValue, true)
        XCTAssertEqual(success.result?["device"]?.objectValue?["identity"]?.stringValue, "HW-123")
        XCTAssertEqual(success.result?["preferences"]?.objectValue?["notificationAccess"]?.stringValue, "applied")
        XCTAssertFalse(success.next?.isEmpty ?? true)

        let shizukuDescriptor = ControlCommandSchema.descriptor(for: "shizuku.setup")
        XCTAssertEqual(shizukuDescriptor?.mutating, true)
        XCTAssertEqual(shizukuDescriptor?.requiresBle, false)
        model.setup.shizukuDownloader = {
            ShizukuInstaller.Download(path: apkURL.path, version: "vtest")
        }
        let shizuku = await model.control.handleControlRequest(ControlRequest(method: "shizuku.setup"), caller: "test")
        XCTAssertTrue(shizuku.ok, shizuku.error?.message ?? "")
        XCTAssertEqual(shizuku.result?["installed"]?.boolValue, true)
        XCTAssertEqual(shizuku.result?["started"]?.boolValue, false)
        XCTAssertEqual(shizuku.result?["version"]?.stringValue, "vtest")
        XCTAssertFalse(shizuku.next?.isEmpty ?? true)
    }

    @MainActor
    func testAppModelControlGatingAndStatus() async {
        let suiteName = "ControlServerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        defer { model.control.controlServer?.stop() }

        XCTAssertTrue(model.settings.aiAgentControlEnabled)
        model.settings.aiAgentControlEnabled = false
        let disabledResp = await model.control.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertFalse(disabledResp.ok)
        XCTAssertEqual(disabledResp.error?.code, "disabled")
        XCTAssertEqual(disabledResp.error?.exitCode, 2)

        model.settings.aiAgentControlEnabled = true
        let statusResp = await model.control.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertTrue(statusResp.ok)
        XCTAssertEqual(statusResp.result?["bleConnected"]?.boolValue, false)
        // Screen/foreground state is omitted while unknown (no telemetry yet).
        XCTAssertNil(statusResp.result?["screenOn"])
        XCTAssertNil(statusResp.result?["foregroundApp"])
        XCTAssertNil(statusResp.result?["previousApp"])

        model.device.applyTelemetry(DeviceTelemetry(
            batteryPct: 50, isCharging: false, ringerMode: nil, notificationCount: 0,
            isScreenOn: false, foregroundApp: "com.example.chat", previousApp: "com.example.mail"
        ))
        let phoneResp = await model.control.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertEqual(phoneResp.result?["screenOn"]?.boolValue, false)
        XCTAssertEqual(phoneResp.result?["foregroundApp"]?.stringValue, "com.example.chat")
        XCTAssertEqual(phoneResp.result?["previousApp"]?.stringValue, "com.example.mail")

        let adbResp = await model.control.handleControlRequest(ControlRequest(method: "adb.connect"), caller: "test")
        XCTAssertFalse(adbResp.ok)
        XCTAssertEqual(adbResp.error?.code, "ble_disconnected")
        XCTAssertEqual(adbResp.error?.exitCode, 3)
        XCTAssertEqual(adbResp.error?.retryable, true)

        let filesResp = await model.control.handleControlRequest(
            ControlRequest(method: "files.list", params: ["path": .string("/")]), caller: "test")
        XCTAssertFalse(filesResp.ok)
        XCTAssertEqual(filesResp.error?.code, "ble_disconnected")
        XCTAssertEqual(filesResp.error?.exitCode, 3)

        let unknownResp = await model.control.handleControlRequest(ControlRequest(method: "nope"), caller: "test")
        XCTAssertFalse(unknownResp.ok)
        XCTAssertEqual(unknownResp.error?.code, "unknown_method")
        XCTAssertEqual(unknownResp.error?.retryable, false)
    }

    @MainActor
    func testDryRunDestructiveGateAndIdempotency() async throws {
        let suiteName = "ControlServerTests-Hardening-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        defer { model.control.controlServer?.stop() }
        model.settings.aiAgentControlEnabled = true
        model.link.isGattConnected = true
        model.control.screenLockedProvider = { false }
        model.caffeinate.assertionProvider = { 4242 }

        // files.* are read-tier schema entries.
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.find")?.mutating, false)
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.find")?.destructive, false)
        XCTAssertTrue(ControlCommandSchema.descriptor(for: "files.find")?.params.contains { $0.name == "maxResults" } == true)
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.list")?.params.first?.name, "path")
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.stat")?.params.first?.required, true)

        // files.find bounds enforced at validation (dry-run path).
        let dryBadBound = await model.control.handleControlRequest(
            ControlRequest(method: "files.find", params: ["maxResults": .int(99999)], dryRun: true), caller: "test")
        XCTAssertFalse(dryBadBound.ok)
        XCTAssertEqual(dryBadBound.error?.code, "invalid_params")
        let dryGood = await model.control.handleControlRequest(
            ControlRequest(method: "files.find", params: ["pattern": .string("pan")], dryRun: true), caller: "test")
        XCTAssertTrue(dryGood.ok)

        // Typed schema drives the gates.
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.upload")?.params.first?.required, true)
        XCTAssertNil(ControlCommandSchema.descriptor(for: "share.send"))
        XCTAssertNil(ControlCommandSchema.descriptor(for: "share.download"))
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "adb.disconnect")?.destructive, true)
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "schema")?.mutating, false)

        // Dry-run validates without executing.
        let dryOn = await model.control.handleControlRequest(
            ControlRequest(method: "caffeinate.on", dryRun: true), caller: "test")
        XCTAssertTrue(dryOn.ok)
        XCTAssertEqual(dryOn.result?["dryRun"]?.boolValue, true)
        XCTAssertFalse(model.caffeinate.isActive)

        let dryMissing = await model.control.handleControlRequest(
            ControlRequest(method: "files.upload", params: ["paths": .array([.string("/nonexistent/adbble-test-file")] )], dryRun: true),
            caller: "test")
        XCTAssertFalse(dryMissing.ok)
        XCTAssertEqual(dryMissing.error?.code, "file_not_found")

        // files.download --waiting takes no paths (dry-run catches it too).
        let dryWaitingPaths = await model.control.handleControlRequest(
            ControlRequest(method: "files.download", params: [
                "waiting": .bool(true),
                "paths": .array([.string("/Download/x.jpg")])
            ], dryRun: true), caller: "test")
        XCTAssertFalse(dryWaitingPaths.ok)
        XCTAssertEqual(dryWaitingPaths.error?.code, "invalid_params")

        // Dry-run preview resolves dest/overwrite without executing.
        let dryDownload = await model.control.handleControlRequest(
            ControlRequest(method: "files.download", params: [
                "paths": .array([.string("/Download/x.jpg")])
            ], dryRun: true), caller: "test")
        XCTAssertTrue(dryDownload.ok)
        XCTAssertEqual(dryDownload.result?["overwrite"]?.boolValue, false)
        XCTAssertTrue(dryDownload.result?["dest"]?.stringValue?.hasSuffix("Downloads") == true)
        XCTAssertEqual(dryDownload.result?["requiresBle"]?.boolValue, true)
        XCTAssertNotNil(dryDownload.result?["params"]?.objectValue?["paths"])

        // Destructive without confirm -> structured refusal, nothing ran.
        let unconfirmed = await model.control.handleControlRequest(ControlRequest(method: "unmount"), caller: "test")
        XCTAssertFalse(unconfirmed.ok)
        XCTAssertEqual(unconfirmed.error?.code, "confirmation_required")
        XCTAssertEqual(unconfirmed.error?.retryable, false)

        let confirmed = await model.control.handleControlRequest(ControlRequest(method: "unmount", confirm: true), caller: "test")
        XCTAssertTrue(confirmed.ok)

        // Idempotency: same key replays the stored result, no re-execution.
        // Re-assert linked state at point of use: on CI runners the real
        // CBCentralManager state callback (never poweredOn, reports false)
        // lands async during the awaits above and flips the manual flag.
        model.link.isGattConnected = true
        let first = await model.control.handleControlRequest(
            ControlRequest(method: "caffeinate.on", idempotencyKey: "k1"), caller: "test")
        XCTAssertTrue(first.ok)
        XCTAssertTrue(model.caffeinate.isActive)
        model.caffeinate.stop(reason: "test")

        let replay = await model.control.handleControlRequest(
            ControlRequest(method: "caffeinate.on", idempotencyKey: "k1"), caller: "test")
        XCTAssertTrue(replay.ok)
        XCTAssertEqual(replay.result?["ttlSeconds"]?.intValue, first.result?["ttlSeconds"]?.intValue)
        XCTAssertFalse(model.caffeinate.isActive)
    }

}
