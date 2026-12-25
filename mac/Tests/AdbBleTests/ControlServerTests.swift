@testable import AdbBle
import AdbBleControl
import Darwin
import XCTest

final class ControlServerTests: XCTestCase {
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
        model.aiAgentControlEnabled = true
        model.isGattConnected = true

        let mount = await model.handleControlRequest(
            ControlRequest(method: "mount", params: ["headless": .bool(true)], dryRun: true), caller: "test")
        XCTAssertTrue(mount.ok)
        XCTAssertEqual(mount.result?["headless"]?.boolValue, true)
        XCTAssertEqual(mount.result?["alreadyServing"]?.boolValue, false)
        XCTAssertNil(mount.result?["url"])

        let dl = await model.handleControlRequest(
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
        defer { model.controlServer?.stop() }
        model.aiAgentControlEnabled = true

        let descriptor = ControlCommandSchema.descriptor(for: "setup")
        XCTAssertEqual(descriptor?.mutating, true)
        XCTAssertEqual(descriptor?.destructive, false)
        XCTAssertEqual(descriptor?.requiresBle, false)
        XCTAssertEqual(descriptor?.params.first { $0.name == "intent" }?.enumValues, ["add", "update", "reinstall"])

        let dry = await model.handleControlRequest(
            ControlRequest(method: "setup", params: ["intent": .string("reinstall")], dryRun: true), caller: "test")
        XCTAssertTrue(dry.ok)
        XCTAssertEqual(dry.result?["requiresConfirmation"]?.boolValue, true)
        XCTAssertEqual(dry.result?["intent"]?.stringValue, "reinstall")
        XCTAssertTrue(adb.installedPaths.isEmpty)

        let unconfirmed = await model.handleControlRequest(
            ControlRequest(method: "setup", params: ["intent": .string("reinstall")]), caller: "test")
        XCTAssertFalse(unconfirmed.ok)
        XCTAssertEqual(unconfirmed.error?.code, "confirmation_required")
        XCTAssertFalse(unconfirmed.next?.isEmpty ?? true)
        XCTAssertTrue(adb.installedPaths.isEmpty)

        let noDevice = await model.handleControlRequest(ControlRequest(method: "setup"), caller: "test")
        XCTAssertFalse(noDevice.ok)
        XCTAssertEqual(noDevice.error?.code, "no_device")
        XCTAssertFalse(noDevice.next?.isEmpty ?? true)
        XCTAssertFalse(noDevice.error?.hint?.isEmpty ?? true)

        let pairOnly = await model.handleControlRequest(
            ControlRequest(method: "setup", params: ["pair": .string("192.168.1.80:37001")]), caller: "test")
        XCTAssertFalse(pairOnly.ok)
        XCTAssertEqual(pairOnly.error?.code, "invalid_params")

        let badConnect = await model.handleControlRequest(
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
        let success = await model.handleControlRequest(ControlRequest(method: "setup"), caller: "test")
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
        let shizuku = await model.handleControlRequest(ControlRequest(method: "shizuku.setup"), caller: "test")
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
        defer { model.controlServer?.stop() }

        XCTAssertTrue(model.aiAgentControlEnabled)
        model.aiAgentControlEnabled = false
        let disabledResp = await model.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertFalse(disabledResp.ok)
        XCTAssertEqual(disabledResp.error?.code, "disabled")
        XCTAssertEqual(disabledResp.error?.exitCode, 2)

        model.aiAgentControlEnabled = true
        let statusResp = await model.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertTrue(statusResp.ok)
        XCTAssertEqual(statusResp.result?["bleConnected"]?.boolValue, false)
        // Screen/foreground state is omitted while unknown (no telemetry yet).
        XCTAssertNil(statusResp.result?["screenOn"])
        XCTAssertNil(statusResp.result?["foregroundApp"])
        XCTAssertNil(statusResp.result?["previousApp"])

        model.applyTelemetry(DeviceTelemetry(
            batteryPct: 50, isCharging: false, ringerMode: nil, notificationCount: 0,
            isScreenOn: false, foregroundApp: "com.example.chat", previousApp: "com.example.mail"
        ))
        let phoneResp = await model.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertEqual(phoneResp.result?["screenOn"]?.boolValue, false)
        XCTAssertEqual(phoneResp.result?["foregroundApp"]?.stringValue, "com.example.chat")
        XCTAssertEqual(phoneResp.result?["previousApp"]?.stringValue, "com.example.mail")

        let adbResp = await model.handleControlRequest(ControlRequest(method: "adb.connect"), caller: "test")
        XCTAssertFalse(adbResp.ok)
        XCTAssertEqual(adbResp.error?.code, "ble_disconnected")
        XCTAssertEqual(adbResp.error?.exitCode, 3)
        XCTAssertEqual(adbResp.error?.retryable, true)

        let filesResp = await model.handleControlRequest(
            ControlRequest(method: "files.list", params: ["path": .string("/")]), caller: "test")
        XCTAssertFalse(filesResp.ok)
        XCTAssertEqual(filesResp.error?.code, "ble_disconnected")
        XCTAssertEqual(filesResp.error?.exitCode, 3)

        let unknownResp = await model.handleControlRequest(ControlRequest(method: "nope"), caller: "test")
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
        defer { model.controlServer?.stop() }
        model.aiAgentControlEnabled = true
        model.isGattConnected = true
        model.screenLockedProvider = { false }
        model.caffeinateAssertionProvider = { 4242 }

        // files.* are read-tier schema entries.
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.find")?.mutating, false)
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.find")?.destructive, false)
        XCTAssertTrue(ControlCommandSchema.descriptor(for: "files.find")?.params.contains { $0.name == "maxResults" } == true)
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.list")?.params.first?.name, "path")
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.stat")?.params.first?.required, true)

        // files.find bounds enforced at validation (dry-run path).
        let dryBadBound = await model.handleControlRequest(
            ControlRequest(method: "files.find", params: ["maxResults": .int(99999)], dryRun: true), caller: "test")
        XCTAssertFalse(dryBadBound.ok)
        XCTAssertEqual(dryBadBound.error?.code, "invalid_params")
        let dryGood = await model.handleControlRequest(
            ControlRequest(method: "files.find", params: ["pattern": .string("pan")], dryRun: true), caller: "test")
        XCTAssertTrue(dryGood.ok)

        // Typed schema drives the gates.
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.upload")?.params.first?.required, true)
        XCTAssertNil(ControlCommandSchema.descriptor(for: "share.send"))
        XCTAssertNil(ControlCommandSchema.descriptor(for: "share.download"))
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "adb.disconnect")?.destructive, true)
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "schema")?.mutating, false)

        // Dry-run validates without executing.
        let dryOn = await model.handleControlRequest(
            ControlRequest(method: "caffeinate.on", dryRun: true), caller: "test")
        XCTAssertTrue(dryOn.ok)
        XCTAssertEqual(dryOn.result?["dryRun"]?.boolValue, true)
        XCTAssertFalse(model.isCaffeinateActive)

        let dryMissing = await model.handleControlRequest(
            ControlRequest(method: "files.upload", params: ["paths": .array([.string("/nonexistent/adbble-test-file")] )], dryRun: true),
            caller: "test")
        XCTAssertFalse(dryMissing.ok)
        XCTAssertEqual(dryMissing.error?.code, "file_not_found")

        // files.download --waiting takes no paths (dry-run catches it too).
        let dryWaitingPaths = await model.handleControlRequest(
            ControlRequest(method: "files.download", params: [
                "waiting": .bool(true),
                "paths": .array([.string("/Download/x.jpg")])
            ], dryRun: true), caller: "test")
        XCTAssertFalse(dryWaitingPaths.ok)
        XCTAssertEqual(dryWaitingPaths.error?.code, "invalid_params")

        // Dry-run preview resolves dest/overwrite without executing.
        let dryDownload = await model.handleControlRequest(
            ControlRequest(method: "files.download", params: [
                "paths": .array([.string("/Download/x.jpg")])
            ], dryRun: true), caller: "test")
        XCTAssertTrue(dryDownload.ok)
        XCTAssertEqual(dryDownload.result?["overwrite"]?.boolValue, false)
        XCTAssertTrue(dryDownload.result?["dest"]?.stringValue?.hasSuffix("Downloads") == true)
        XCTAssertEqual(dryDownload.result?["requiresBle"]?.boolValue, true)
        XCTAssertNotNil(dryDownload.result?["params"]?.objectValue?["paths"])

        // Destructive without confirm -> structured refusal, nothing ran.
        let unconfirmed = await model.handleControlRequest(ControlRequest(method: "unmount"), caller: "test")
        XCTAssertFalse(unconfirmed.ok)
        XCTAssertEqual(unconfirmed.error?.code, "confirmation_required")
        XCTAssertEqual(unconfirmed.error?.retryable, false)

        let confirmed = await model.handleControlRequest(ControlRequest(method: "unmount", confirm: true), caller: "test")
        XCTAssertTrue(confirmed.ok)

        // Idempotency: same key replays the stored result, no re-execution.
        // Re-assert linked state at point of use: on CI runners the real
        // CBCentralManager state callback (never poweredOn, reports false)
        // lands async during the awaits above and flips the manual flag.
        model.isGattConnected = true
        let first = await model.handleControlRequest(
            ControlRequest(method: "caffeinate.on", idempotencyKey: "k1"), caller: "test")
        XCTAssertTrue(first.ok)
        XCTAssertTrue(model.isCaffeinateActive)
        model.stopCaffeinate(reason: "test")

        let replay = await model.handleControlRequest(
            ControlRequest(method: "caffeinate.on", idempotencyKey: "k1"), caller: "test")
        XCTAssertTrue(replay.ok)
        XCTAssertEqual(replay.result?["ttlSeconds"]?.intValue, first.result?["ttlSeconds"]?.intValue)
        XCTAssertFalse(model.isCaffeinateActive)
    }

    @MainActor
    func testCaffeinateLifecycleAndSafetyGuards() async {
        let suiteName = "ControlServerTests-Caffeinate-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        defer {
            model.stopCaffeinate()
            model.controlServer?.stop()
        }
        model.aiAgentControlEnabled = true
        model.screenLockedProvider = { false }
        model.caffeinateAssertionProvider = { 4242 }

        // 1. BLE disconnected -> fail fast with exitCode 3
        let bleDown = await model.handleControlRequest(ControlRequest(method: "caffeinate.on"), caller: "test")
        XCTAssertFalse(bleDown.ok)
        XCTAssertEqual(bleDown.error?.code, "ble_disconnected")
        XCTAssertEqual(bleDown.error?.exitCode, 3)

        // 2. Screen locked -> fail fast with screen_locked
        model.isGattConnected = true
        model.screenLockedProvider = { true }
        let locked = await model.handleControlRequest(ControlRequest(method: "caffeinate.on"), caller: "test")
        XCTAssertFalse(locked.ok)
        XCTAssertEqual(locked.error?.code, "screen_locked")
        XCTAssertEqual(locked.error?.exitCode, 1)

        // 3. Acquire with TTL > 1800 -> clamped to 1800
        model.screenLockedProvider = { false }
        model.caffeinateAssertionProvider = { 4242 }
        let acquired = await model.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(9999)]),
            caller: "test"
        )
        XCTAssertTrue(acquired.ok)
        XCTAssertEqual(acquired.result?["active"]?.boolValue, true)
        XCTAssertEqual(acquired.result?["ttlSeconds"]?.intValue, 1800)
        XCTAssertEqual(acquired.result?["clamped"]?.boolValue, true)
        XCTAssertTrue(model.isCaffeinateActive)

        let status = await model.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertEqual(status.result?["caffeinateActive"]?.boolValue, true)

        // 4. BLE disconnect drops caffeinate automatically
        model.handleGattStatus(false)
        XCTAssertFalse(model.isCaffeinateActive)
        XCTAssertEqual(model.caffeinateAssertionID, 0)

        // 5. Re-acquire then disable AI agent control -> drops caffeinate
        model.isGattConnected = true
        let reacquired = await model.handleControlRequest(ControlRequest(method: "caffeinate.on"), caller: "test")
        XCTAssertTrue(reacquired.ok)
        XCTAssertEqual(reacquired.result?["ttlSeconds"]?.intValue, 600)
        XCTAssertEqual(reacquired.result?["clamped"]?.boolValue, false)

        model.aiAgentControlEnabled = false
        XCTAssertFalse(model.isCaffeinateActive)
        XCTAssertEqual(model.caffeinateAssertionID, 0)

        // 6. Explicit caffeinate.off is idempotent
        model.aiAgentControlEnabled = true
        let offResp = await model.handleControlRequest(ControlRequest(method: "caffeinate.off"), caller: "test")
        XCTAssertTrue(offResp.ok)
        XCTAssertEqual(offResp.result?["active"]?.boolValue, false)
    }

    @MainActor
    func testHintsDoctorDownloadAndIdempotencyBinding() async {
        let suiteName = "ControlServerTests-Hardening2-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        defer { model.controlServer?.stop() }
        model.aiAgentControlEnabled = true

        // Errors carry a recovery hint derived from the code.
        let bleDown = await model.handleControlRequest(ControlRequest(method: "adb.connect"), caller: "test")
        XCTAssertFalse(bleDown.ok)
        XCTAssertEqual(bleDown.error?.code, "ble_disconnected")
        XCTAssertTrue(bleDown.error?.hint?.contains("adbble status") == true)

        // files.download is a mutating, BLE-gated verb with required paths.
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.download")?.mutating, true)
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.download")?.params.first?.name, "paths")
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.download")?.params.first?.required, true)
        XCTAssertNotNil(ControlCommandSchema.descriptor(for: "files.download")?.params.first { $0.name == "waiting" })
        let downloadResp = await model.handleControlRequest(
            ControlRequest(method: "files.download", params: ["paths": .array([.string("/Download/x.jpg")])]), caller: "test")
        XCTAssertFalse(downloadResp.ok)
        XCTAssertEqual(downloadResp.error?.code, "ble_disconnected")
        XCTAssertEqual(downloadResp.error?.exitCode, 3)

        // Schema constraints are machine-readable now.
        let maxResults = ControlCommandSchema.descriptor(for: "files.find")?.params.first { $0.name == "maxResults" }
        XCTAssertEqual(maxResults?.maxValue, 1000)
        XCTAssertEqual(maxResults?.defaultValue, .int(50))
        let tail = ControlCommandSchema.descriptor(for: "logs")?.params.first
        XCTAssertEqual(tail?.maxValue, 200)

        // doctor: read-tier probe returning the status payload (CLI owns
        // readiness from its socket-file checks + this answer).
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "doctor")?.mutating, false)
        let doctorResp = await model.handleControlRequest(ControlRequest(method: "doctor"), caller: "test")
        XCTAssertTrue(doctorResp.ok)
        XCTAssertEqual(doctorResp.result?["bleConnected"]?.boolValue, false) // BLE is down in this test

        // logs: wrong-typed tail is an error, never a silent default.
        let badTail = await model.handleControlRequest(
            ControlRequest(method: "logs", params: ["tail": .string("x")]), caller: "test")
        XCTAssertFalse(badTail.ok)
        XCTAssertEqual(badTail.error?.code, "invalid_params")

        // logs: above-max clamps (schema opt-in) and signals it.
        let clampedTail = await model.handleControlRequest(
            ControlRequest(method: "logs", params: ["tail": .int(9999)]), caller: "test")
        XCTAssertTrue(clampedTail.ok)
        XCTAssertEqual(clampedTail.result?["clamped"]?.boolValue, true)

        // Generic boundary: unknown params and read-command idempotency
        // keys reject instead of being silently ignored.
        let unknownParam = await model.handleControlRequest(
            ControlRequest(method: "status", params: ["bogus": .int(1)]), caller: "test")
        XCTAssertFalse(unknownParam.ok)
        XCTAssertEqual(unknownParam.error?.code, "invalid_params")
        let readKey = await model.handleControlRequest(
            ControlRequest(method: "status", idempotencyKey: "read-k"), caller: "test")
        XCTAssertFalse(readKey.ok)
        XCTAssertEqual(readKey.error?.code, "invalid_params")

        // Every CLI-local/server code carries a recovery hint.
        for code in ["missing_path", "missing_paths", "screen_locked", "partial_failure", "invalid_request"] {
            XCTAssertNotNil(ControlError(code: code, message: "x").hint, code)
        }

        // Status omits the transfer snapshot until a transfer exists.
        let statusResp = await model.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertTrue(statusResp.ok)
        XCTAssertNil(statusResp.result?["transfer"])
        XCTAssertNotNil(statusResp.meta.latencyMs)

        // Idempotency: same key + same params replays; same key + changed
        // params conflicts instead of silently replaying.
        model.isGattConnected = true
        model.screenLockedProvider = { false }
        model.caffeinateAssertionProvider = { 4242 }
        let first = await model.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(120)], idempotencyKey: "bind-k"), caller: "test")
        XCTAssertTrue(first.ok)
        model.stopCaffeinate(reason: "test")
        let replay = await model.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(120)], idempotencyKey: "bind-k"), caller: "test")
        XCTAssertTrue(replay.ok)
        XCTAssertFalse(model.isCaffeinateActive)
        let conflict = await model.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(300)], idempotencyKey: "bind-k"), caller: "test")
        XCTAssertFalse(conflict.ok)
        XCTAssertEqual(conflict.error?.code, "idempotency_conflict")
        XCTAssertEqual(conflict.error?.retryable, false)
        XCTAssertFalse(model.isCaffeinateActive)

        // Dry-run never replays a real execution under the same key: it
        // validates and reports dryRun instead of the stored response.
        let dryAfterReal = await model.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(120)], dryRun: true, idempotencyKey: "bind-k"), caller: "test")
        XCTAssertTrue(dryAfterReal.ok)
        XCTAssertEqual(dryAfterReal.result?["dryRun"]?.boolValue, true)

        // `wait` is part of the fingerprint: same key + flipped wait conflicts.
        let waitConflict = await model.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(120)], wait: true, idempotencyKey: "bind-k"), caller: "test")
        XCTAssertFalse(waitConflict.ok)
        XCTAssertEqual(waitConflict.error?.code, "idempotency_conflict")

        // Status snapshot reflects a live transfer; files.upload refuses
        // honestly while one is active instead of claiming `started`.
        model.transfer = TransferState(
            direction: .outgoing, displayName: "probe.txt", isFolder: false,
            itemCount: 1, totalBytes: 100, completedBytes: 40, phase: .progress
        )
        let statusWithTransfer = await model.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        let snapshot = statusWithTransfer.result?["transfer"]?.objectValue
        XCTAssertEqual(snapshot?["phase"]?.stringValue, "progress")
        XCTAssertEqual(snapshot?["completedBytes"]?.intValue, 40)
        let probeURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("adbble-busy-probe.txt")
        try? "x".write(to: probeURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: probeURL) }
        let busyResp = await model.handleControlRequest(
            ControlRequest(method: "files.upload", params: ["paths": .array([.string(probeURL.path)])]), caller: "test")
        XCTAssertFalse(busyResp.ok)
        XCTAssertEqual(busyResp.error?.code, "transfer_busy")
        XCTAssertEqual(busyResp.error?.retryable, true)
    }

    /// Echo server answering every request with `echo` (raw method when nil).
    private func echoServer(_ echo: String? = nil) -> ControlServer {
        ControlServer { request, _ in
            .success(id: request.id, method: request.method, result: [
                "echo": .string(echo ?? request.method)
            ])
        }
    }

    /// One socket round-trip against the shared control path.
    private func exchange(method: String = "status") throws -> ControlResponse {
        let sockPath = ControlSocketConfig.socketURL.path
        let fd = ControlSocket.connect(path: sockPath)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { close(fd) } }
        var reqData = try JSONEncoder().encode(ControlRequest(id: "t-\(method)", method: method))
        reqData.append(0x0A)
        XCTAssertTrue(ControlSocket.writeAll(fd: fd, data: reqData))
        let line = ControlSocket.readLine(fd: fd, maxBytes: ControlSocketConfig.maxPayloadBytes)
        return try JSONDecoder().decode(ControlResponse.self, from: line)
    }

    func testControlServerHealsMissingSocketFile() throws {
        let server = echoServer()
        server.start()
        defer { server.stop() }

        let sockPath = ControlSocketConfig.socketURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))

        // External unlink (another instance's teardown, cleanup sweep):
        // the listener fd survives on an orphan inode, the path is gone.
        XCTAssertEqual(unlink(sockPath), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sockPath))

        // start()/ensure must rebind instead of trusting `isRunning`.
        server.start()
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))

        let response = try exchange()
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.result?["echo"]?.stringValue, "status")
    }

    func testControlServerStandsDownWhenForeignListenerOwnsPath() throws {
        let sockPath = ControlSocketConfig.socketURL.path
        let first = echoServer("first")
        first.start()
        defer { first.stop() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))

        // A second instance must not steal the path back: it probes, sees a
        // live listener, and stands down without binding.
        let second = echoServer("second")
        second.start()
        defer { second.stop() }
        XCTAssertFalse(second.isRunning)

        let response = try exchange()
        XCTAssertEqual(response.result?["echo"]?.stringValue, "first")
    }

    func testControlServerStopDoesNotUnlinkForeignSocket() throws {
        let sockPath = ControlSocketConfig.socketURL.path
        let server = echoServer("first")
        server.start()
        defer { server.stop() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))

        // A non-cooperating foreign process takes the path (unlink ours,
        // bind its own raw listener there).
        XCTAssertEqual(unlink(sockPath), 0)
        let rawFD = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(rawFD, 0)
        defer { close(rawFD) }
        guard var addr = ControlSocket.makeAddress(path: sockPath) else {
            XCTFail("socket path too long")
            return
        }
        let bindResult = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(rawFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindResult, 0)
        XCTAssertEqual(Darwin.listen(rawFD, 4), 0)

        // Stopping ours must not unlink the foreign socket file.
        server.stop()
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))
    }

    @MainActor
    func testEnsureControlServerRebindsAfterExternalUnlink() {
        let suiteName = "ControlServerTests-Heal-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        defer {
            model.cancelControlEnsureTimer()
            model.controlServer?.stop()
        }
        model.aiAgentControlEnabled = true

        let sockPath = ControlSocketConfig.socketURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))
        XCTAssertEqual(unlink(sockPath), 0)

        // Wake/activation path: ensure heals without toggling the setting.
        model.ensureControlServer()
        XCTAssertTrue(model.aiAgentControlEnabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))

        model.aiAgentControlEnabled = false
        XCTAssertFalse(FileManager.default.fileExists(atPath: sockPath))
        model.ensureControlServer()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sockPath))
    }

    @MainActor
    func testLaunchStartsControlServerFromPersistedSetting() {
        let suiteName = "ControlServerTests-Launch-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        // Persisted ON before the model exists: init alone (no Settings
        // visit, no toggle) must bring the socket up.
        defaults.set(true, forKey: AppModel.Keys.aiAgentControlEnabled)

        let model = AppModel(defaults: defaults)
        defer {
            model.cancelControlEnsureTimer()
            model.controlServer?.stop()
        }
        XCTAssertTrue(model.aiAgentControlEnabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ControlSocketConfig.socketURL.path))
    }
}
