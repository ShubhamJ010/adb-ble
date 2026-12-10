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

    @MainActor
    func testAppModelControlGatingAndStatus() async {
        let suiteName = "ControlServerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        defer { model.controlServer?.stop() }

        XCTAssertFalse(model.aiAgentControlEnabled)
        let disabledResp = await model.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertFalse(disabledResp.ok)
        XCTAssertEqual(disabledResp.error?.code, "disabled")
        XCTAssertEqual(disabledResp.error?.exitCode, 2)

        model.aiAgentControlEnabled = true
        let statusResp = await model.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertTrue(statusResp.ok)
        XCTAssertEqual(statusResp.result?["bleConnected"]?.boolValue, false)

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
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "share.send")?.params.first?.required, true)
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "adb.disconnect")?.destructive, true)
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "schema")?.mutating, false)

        // Dry-run validates without executing.
        let dryOn = await model.handleControlRequest(
            ControlRequest(method: "caffeinate.on", dryRun: true), caller: "test")
        XCTAssertTrue(dryOn.ok)
        XCTAssertEqual(dryOn.result?["dryRun"]?.boolValue, true)
        XCTAssertFalse(model.isCaffeinateActive)

        let dryMissing = await model.handleControlRequest(
            ControlRequest(method: "share.send", params: ["paths": .array([.string("/nonexistent/adbble-test-file")] )], dryRun: true),
            caller: "test")
        XCTAssertFalse(dryMissing.ok)
        XCTAssertEqual(dryMissing.error?.code, "file_not_found")

        // Destructive without confirm -> structured refusal, nothing ran.
        let unconfirmed = await model.handleControlRequest(ControlRequest(method: "unmount"), caller: "test")
        XCTAssertFalse(unconfirmed.ok)
        XCTAssertEqual(unconfirmed.error?.code, "confirmation_required")
        XCTAssertEqual(unconfirmed.error?.retryable, false)

        let confirmed = await model.handleControlRequest(ControlRequest(method: "unmount", confirm: true), caller: "test")
        XCTAssertTrue(confirmed.ok)

        // Idempotency: same key replays the stored result, no re-execution.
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
}
