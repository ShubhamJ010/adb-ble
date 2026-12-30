@testable import AdbBle
import AdbBleControl
import Darwin
import XCTest

extension ControlServerTests {
    @MainActor
    func testCaffeinateLifecycleAndSafetyGuards() async {
        let suiteName = "ControlServerTests-Caffeinate-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        defer {
            model.caffeinate.stop()
            model.control.controlServer?.stop()
        }
        model.settings.aiAgentControlEnabled = true
        model.control.screenLockedProvider = { false }
        model.caffeinate.assertionProvider = { 4242 }

        // 1. BLE disconnected -> fail fast with exitCode 3
        let bleDown = await model.control.handleControlRequest(ControlRequest(method: "caffeinate.on"), caller: "test")
        XCTAssertFalse(bleDown.ok)
        XCTAssertEqual(bleDown.error?.code, "ble_disconnected")
        XCTAssertEqual(bleDown.error?.exitCode, 3)

        // 2. Screen locked -> fail fast with screen_locked
        model.link.isGattConnected = true
        model.control.screenLockedProvider = { true }
        let locked = await model.control.handleControlRequest(ControlRequest(method: "caffeinate.on"), caller: "test")
        XCTAssertFalse(locked.ok)
        XCTAssertEqual(locked.error?.code, "screen_locked")
        XCTAssertEqual(locked.error?.exitCode, 1)

        // 3. Acquire with TTL > 1800 -> clamped to 1800
        model.control.screenLockedProvider = { false }
        model.caffeinate.assertionProvider = { 4242 }
        let acquired = await model.control.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(9999)]),
            caller: "test"
        )
        XCTAssertTrue(acquired.ok)
        XCTAssertEqual(acquired.result?["active"]?.boolValue, true)
        XCTAssertEqual(acquired.result?["ttlSeconds"]?.intValue, 1800)
        XCTAssertEqual(acquired.result?["clamped"]?.boolValue, true)
        XCTAssertTrue(model.caffeinate.isActive)

        let status = await model.control.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertEqual(status.result?["caffeinateActive"]?.boolValue, true)

        // 4. BLE disconnect drops caffeinate automatically
        model.link.handleGattStatus(false)
        XCTAssertFalse(model.caffeinate.isActive)
        XCTAssertEqual(model.caffeinate.assertionID, 0)

        // 5. Re-acquire then disable AI agent control -> drops caffeinate
        model.link.isGattConnected = true
        let reacquired = await model.control.handleControlRequest(ControlRequest(method: "caffeinate.on"), caller: "test")
        XCTAssertTrue(reacquired.ok)
        XCTAssertEqual(reacquired.result?["ttlSeconds"]?.intValue, 600)
        XCTAssertEqual(reacquired.result?["clamped"]?.boolValue, false)

        model.settings.aiAgentControlEnabled = false
        XCTAssertFalse(model.caffeinate.isActive)
        XCTAssertEqual(model.caffeinate.assertionID, 0)

        // 6. Explicit caffeinate.off is idempotent
        model.settings.aiAgentControlEnabled = true
        let offResp = await model.control.handleControlRequest(ControlRequest(method: "caffeinate.off"), caller: "test")
        XCTAssertTrue(offResp.ok)
        XCTAssertEqual(offResp.result?["active"]?.boolValue, false)
    }

    @MainActor
    func testHintsDoctorDownloadAndIdempotencyBinding() async {
        let suiteName = "ControlServerTests-Hardening2-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        defer { model.control.controlServer?.stop() }
        model.settings.aiAgentControlEnabled = true

        await assertControlErrorsAndSchema(model)

        // Idempotency: same key + same params replays; same key + changed
        // params conflicts instead of silently replaying.
        model.link.isGattConnected = true
        model.control.screenLockedProvider = { false }
        model.caffeinate.assertionProvider = { 4242 }
        let first = await model.control.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(120)], idempotencyKey: "bind-k"), caller: "test")
        XCTAssertTrue(first.ok)
        model.caffeinate.stop(reason: "test")
        let replay = await model.control.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(120)], idempotencyKey: "bind-k"), caller: "test")
        XCTAssertTrue(replay.ok)
        XCTAssertFalse(model.caffeinate.isActive)
        let conflict = await model.control.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(300)], idempotencyKey: "bind-k"), caller: "test")
        XCTAssertFalse(conflict.ok)
        XCTAssertEqual(conflict.error?.code, "idempotency_conflict")
        XCTAssertEqual(conflict.error?.retryable, false)
        XCTAssertFalse(model.caffeinate.isActive)

        // Dry-run never replays a real execution under the same key: it
        // validates and reports dryRun instead of the stored response.
        let dryAfterReal = await model.control.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(120)], dryRun: true, idempotencyKey: "bind-k"), caller: "test")
        XCTAssertTrue(dryAfterReal.ok)
        XCTAssertEqual(dryAfterReal.result?["dryRun"]?.boolValue, true)

        // `wait` is part of the fingerprint: same key + flipped wait conflicts.
        let waitConflict = await model.control.handleControlRequest(
            ControlRequest(method: "caffeinate.on", params: ["ttl": .int(120)], wait: true, idempotencyKey: "bind-k"), caller: "test")
        XCTAssertFalse(waitConflict.ok)
        XCTAssertEqual(waitConflict.error?.code, "idempotency_conflict")

        // Status snapshot reflects a live transfer; files.upload refuses
        // honestly while one is active instead of claiming `started`.
        model.transferStore.transfer = TransferState(
            direction: .outgoing, displayName: "probe.txt", isFolder: false,
            itemCount: 1, totalBytes: 100, completedBytes: 40, phase: .progress
        )
        let statusWithTransfer = await model.control.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        let snapshot = statusWithTransfer.result?["transfer"]?.objectValue
        XCTAssertEqual(snapshot?["phase"]?.stringValue, "progress")
        XCTAssertEqual(snapshot?["completedBytes"]?.intValue, 40)
        let probeURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("adbble-busy-probe.txt")
        try? "x".write(to: probeURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: probeURL) }
        let busyResp = await model.control.handleControlRequest(
            ControlRequest(method: "files.upload", params: ["paths": .array([.string(probeURL.path)])]), caller: "test")
        XCTAssertFalse(busyResp.ok)
        XCTAssertEqual(busyResp.error?.code, "transfer_busy")
        XCTAssertEqual(busyResp.error?.retryable, true)
    }
    @MainActor
    private func assertControlErrorsAndSchema(_ model: AppModel) async {
        // Errors carry a recovery hint derived from the code.
        let bleDown = await model.control.handleControlRequest(ControlRequest(method: "adb.connect"), caller: "test")
        XCTAssertFalse(bleDown.ok)
        XCTAssertEqual(bleDown.error?.code, "ble_disconnected")
        XCTAssertTrue(bleDown.error?.hint?.contains("adbble status") == true)

        // files.download is a mutating, BLE-gated verb with required paths.
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.download")?.mutating, true)
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.download")?.params.first?.name, "paths")
        XCTAssertEqual(ControlCommandSchema.descriptor(for: "files.download")?.params.first?.required, true)
        XCTAssertNotNil(ControlCommandSchema.descriptor(for: "files.download")?.params.first { $0.name == "waiting" })
        let downloadResp = await model.control.handleControlRequest(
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
        let doctorResp = await model.control.handleControlRequest(ControlRequest(method: "doctor"), caller: "test")
        XCTAssertTrue(doctorResp.ok)
        XCTAssertEqual(doctorResp.result?["bleConnected"]?.boolValue, false) // BLE is down in this test

        // logs: wrong-typed tail is an error, never a silent default.
        let badTail = await model.control.handleControlRequest(
            ControlRequest(method: "logs", params: ["tail": .string("x")]), caller: "test")
        XCTAssertFalse(badTail.ok)
        XCTAssertEqual(badTail.error?.code, "invalid_params")

        // logs: above-max clamps (schema opt-in) and signals it.
        let clampedTail = await model.control.handleControlRequest(
            ControlRequest(method: "logs", params: ["tail": .int(9999)]), caller: "test")
        XCTAssertTrue(clampedTail.ok)
        XCTAssertEqual(clampedTail.result?["clamped"]?.boolValue, true)

        // Generic boundary: unknown params and read-command idempotency
        // keys reject instead of being silently ignored.
        let unknownParam = await model.control.handleControlRequest(
            ControlRequest(method: "status", params: ["bogus": .int(1)]), caller: "test")
        XCTAssertFalse(unknownParam.ok)
        XCTAssertEqual(unknownParam.error?.code, "invalid_params")
        let readKey = await model.control.handleControlRequest(
            ControlRequest(method: "status", idempotencyKey: "read-k"), caller: "test")
        XCTAssertFalse(readKey.ok)
        XCTAssertEqual(readKey.error?.code, "invalid_params")

        // Every CLI-local/server code carries a recovery hint.
        for code in ["missing_path", "missing_paths", "screen_locked", "partial_failure", "invalid_request"] {
            XCTAssertNotNil(ControlError(code: code, message: "x").hint, code)
        }

        // Status omits the transfer snapshot until a transfer exists.
        let statusResp = await model.control.handleControlRequest(ControlRequest(method: "status"), caller: "test")
        XCTAssertTrue(statusResp.ok)
        XCTAssertNil(statusResp.result?["transfer"])
        XCTAssertNotNil(statusResp.meta.latencyMs)
    }


    /// Echo server answering every request with `echo` (raw method when nil).
    func echoServer(_ echo: String? = nil) -> ControlServer {
        ControlServer { request, _ in
            .success(id: request.id, method: request.method, result: [
                "echo": .string(echo ?? request.method)
            ])
        }
    }

    /// One socket round-trip against the shared control path.
    func exchange(method: String = "status") throws -> ControlResponse {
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
            model.control.cancelControlEnsureTimer()
            model.control.controlServer?.stop()
        }
        model.settings.aiAgentControlEnabled = true

        let sockPath = ControlSocketConfig.socketURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))
        XCTAssertEqual(unlink(sockPath), 0)

        // Wake/activation path: ensure heals without toggling the setting.
        model.control.ensureControlServer()
        XCTAssertTrue(model.settings.aiAgentControlEnabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))

        model.settings.aiAgentControlEnabled = false
        XCTAssertFalse(FileManager.default.fileExists(atPath: sockPath))
        model.control.ensureControlServer()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sockPath))
    }

}
