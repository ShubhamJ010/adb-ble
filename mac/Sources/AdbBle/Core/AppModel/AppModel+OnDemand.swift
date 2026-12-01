import Foundation

/// Status of the phone-app update that runs over a temporary ADB session.
enum PhoneUpdateState: Equatable {
    case idle
    case updating(String)
    case updated
    case failed(String)

    var isBusy: Bool {
        if case .updating = self { return true }
        return false
    }

    var message: String? {
        switch self {
        case .idle: return nil
        case .updating(let text): return text
        case .updated: return "Android app updated"
        case .failed(let text): return text
        }
    }
}

/// On-demand ADB: the Mac opens the link over Bluetooth, asks the phone for its
/// wireless ADB port over GATT, runs one task, then closes ADB (and the phone's
/// wireless debugging) again so the phone is not paying for a socket nobody uses.
extension AppModel {
    enum OnDemandAdbError: LocalizedError {
        case busy
        case linkUnavailable
        case noWifi
        case apkMissing
        case badSignature

        var errorDescription: String? {
            switch self {
            case .busy: return "Another ADB task is already running"
            case .linkUnavailable: return "Bluetooth link to the phone is unavailable"
            case .noWifi: return "Phone Wi-Fi address is missing"
            case .apkMissing: return "The bundled Android app is missing — run make android, then make install"
            case .badSignature: return "The bundled APK is not signed with the release key"
            }
        }
    }

    // MARK: - Auto update

    /// Called from CB07 telemetry. Compares the version the phone reports with
    /// the APK bundled in this Mac build and updates once per version.
    func maybeAutoUpdatePhoneApp() {
        guard autoUpdatePhoneApp, isGattConnected else { return }
        guard let code = phoneAppVersionCode, code > 0,
              code < SetupConfig.bundledAppVersionCode
        else { return }
        guard !isOnDemandAdbBusy, pendingUpdateVersion != code else { return }
        pendingUpdateVersion = code
        appendLog(
            "Android app \(code) is older than \(SetupConfig.bundledAppVersionCode) · updating over On-Demand ADB"
        )
        Task { @MainActor in
            await self.updatePhoneApp()
        }
    }

    /// Installs the bundled APK and restores the permissions the phone app needs,
    /// all inside one on-demand ADB session.
    @MainActor
    func updatePhoneApp() async {
        guard !isOnDemandAdbBusy else { return }
        phoneUpdateState = .updating("Preparing the update…")
        do {
            let apkPath = try await verifiedReleaseAPK()
            try await runOnDemandAdb(
                label: "Android app update",
                onPhase: { [weak self] phase in
                    self?.phoneUpdateState = .updating(phase)
                }
            ) { [weak self] serial in
                guard let self else { return }
                self.phoneUpdateState = .updating("Installing version \(SetupConfig.bundledAppVersionName)…")
                _ = try await self.adb.installApp(atPath: apkPath, serial: serial)

                self.phoneUpdateState = .updating("Restoring Android access…")
                for permission in SetupConfig.runtimePermissions {
                    _ = try? await self.adb.shell(
                        ["pm", "grant", SetupConfig.package, permission],
                        serial: serial
                    )
                }
                // Same access setup grants, so an update never regresses the
                // Alerts tab into asking for usage access again.
                _ = try? await self.adb.shell(
                    ["appops", "set", SetupConfig.package, "GET_USAGE_STATS", "allow"],
                    serial: serial
                )

                _ = try? await self.adb.shell(
                    [
                        "am", "start-foreground-service",
                        "-n", SetupConfig.serviceComponent,
                        "--ez", "request_shizuku", "true",
                    ],
                    serial: serial
                )
            }
            phoneUpdateState = .updated
            appendLog("Android app updated · \(SetupConfig.bundledAppVersionName)")
        } catch {
            phoneUpdateState = .failed(error.localizedDescription)
            appendLog("Android app update failed · \(error.localizedDescription)")
        }
    }

    // MARK: - Session

    /// Opens ADB over the Bluetooth link, runs `task`, and disconnects again.
    /// If ADB was already connected before the task, it is left alone.
    @MainActor
    func runOnDemandAdb(
        label: String,
        onPhase: @escaping (String) -> Void = { _ in },
        task: @escaping (String) async throws -> Void
    ) async throws {
        guard !isOnDemandAdbBusy else { throw OnDemandAdbError.busy }
        isOnDemandAdbBusy = true
        // Only a transport that answers get-state is safe to leave open after
        // the task. A stale "connected" flag means this session owns cleanup.
        var keepAdbAfterTask = false
        defer { isOnDemandAdbBusy = false }

        onPhase("Connecting to the phone…")
        if !isGattConnected {
            appendLog("on-demand adb · linking over Bluetooth")
            let linked = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                ble.ensureAdaptiveLink(timeout: 12) { continuation.resume(returning: $0) }
            }
            guard linked else { throw OnDemandAdbError.linkUnavailable }
        }

        // An ADB link the user already keeps open is reused as-is; only a task
        // that needs ADB asks the phone for a port over Bluetooth.
        var activeEndpoint: Endpoint
        if isAdbConnected, let existing = endpoint, existing.hasAdb,
           await adb.isReady(serial: existing.address) {
            activeEndpoint = existing
            keepAdbAfterTask = true
            appendLog("on-demand adb · \(label) · reusing \(existing.address)")
        } else {
            if isAdbConnected, let existing = endpoint, existing.hasAdb {
                appendLog("on-demand adb · \(label) · reused endpoint is offline")
            }
            activeEndpoint = try await openAdbTransport(label: label, onPhase: onPhase)
        }
        isAdbConnected = true
        isAdbConnecting = false
        ble.reportAdbConnectionState(true)

        onPhase("Running \(label)…")
        do {
            try await task(activeEndpoint.address)
        } catch {
            onPhase("Finishing the ADB session…")
            await closeOnDemandAdb(activeEndpoint, wasConnected: keepAdbAfterTask)
            throw error
        }
        onPhase("Finishing the ADB session…")
        await closeOnDemandAdb(activeEndpoint, wasConnected: keepAdbAfterTask)
    }

    /// Opens a fresh transport for a task. One retry with a new phone port
    /// covers the port changing after the phone app restarts.
    @MainActor
    private func openAdbTransport(
        label: String,
        onPhase: @escaping (String) -> Void
    ) async throws -> Endpoint {
        onPhase("Opening a temporary ADB session…")
        var candidate = try await requestAdbEndpointForTask()
        endpoint = candidate
        appendLog("on-demand adb · \(label) · \(candidate.address)")
        do {
            _ = try await adb.connect(to: candidate)
        } catch {
            candidate = try await requestAdbEndpointForTask()
            endpoint = candidate
            _ = try await adb.connect(to: candidate)
        }
        return candidate
    }

    /// Asks the phone for its current wireless ADB endpoint over CB04.
    private func requestAdbEndpointForTask() async throws -> Endpoint {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Endpoint, Error>) in
            ble.requestAdbPort { [weak self] result in
                switch result {
                case .success(let info):
                    let ip = info.ip ?? self?.endpoint?.ip
                    guard let ip, !ip.isEmpty, ip != "0.0.0.0" else {
                        continuation.resume(throwing: OnDemandAdbError.noWifi)
                        return
                    }
                    continuation.resume(returning: Endpoint(ip: ip, port: info.port))
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Closes the session Mac-side and tells the phone to stop wireless ADB, so
    /// the phone is not left with a debugging socket running.
    ///
    /// An install restarts the phone app, which drops the GATT link before this
    /// runs. The stop opcode is a GATT write, so wait briefly for the link to
    /// come back instead of leaving wireless debugging on until the next launch.
    @MainActor
    private func closeOnDemandAdb(_ ep: Endpoint, wasConnected: Bool) async {
        // Leave the user's own session alone only while it still answers.
        // The cached flag can stay true after an install killed the transport.
        if wasConnected, await adb.isReady(serial: ep.address) {
            return
        }
        _ = try? await adb.disconnect(ep)
        // The session was opened only for this task, so stop the daemon too.
        // Nothing restarts it until the next task or an explicit connect.
        stopAdbTracking()
        await adb.killServer()
        isAdbConnected = false
        isAdbConnecting = false
        ble.reportAdbConnectionState(false)

        if !ble.isGattConnected {
            _ = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                ble.ensureAdaptiveLink(timeout: 8) { continuation.resume(returning: $0) }
            }
        }
        // Start the cooldown after the link wait. The phone app may publish one
        // more snapshot with the old port while this close lands.
        blockAdbAutoConnect()
        if ble.isGattConnected {
            ble.disableAdb()
            appendLog("on-demand adb · disconnected · phone wireless debugging off · adb server stopped")
        } else {
            appendLog("on-demand adb · disconnected · adb server stopped · link down so phone wireless debugging stays on")
        }
    }

    // MARK: - Bundled APK

    private func verifiedReleaseAPK() async throws -> String {
        guard let path = setup.apkPath, FileManager.default.fileExists(atPath: path) else {
            throw OnDemandAdbError.apkMissing
        }
        let digest = try await ApkSigner.certificateDigest(apkURL: URL(fileURLWithPath: path))
        guard digest == SetupConfig.releaseSignerSHA256 else {
            throw OnDemandAdbError.badSignature
        }
        return path
    }

    // MARK: - Permission summary

    /// Access the phone app reports over CB07, in the order the Device tab reads.
    static let phonePermissionLabels: [(key: String, label: String)] = [
        ("bt", "Bluetooth"),
        ("notif", "Notifications"),
        ("listener", "Notification access"),
        ("usage", "Usage access"),
        ("shizuku", "Shizuku"),
        ("battery", "Battery unrestricted"),
        ("media", "Photos"),
    ]

    var missingPhonePermissions: [String] {
        Self.phonePermissionLabels
            .filter { phonePermissions[$0.key] == false }
            .map(\.label)
    }
}
