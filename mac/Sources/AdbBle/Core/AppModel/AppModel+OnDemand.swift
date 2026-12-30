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

    static func isPhoneUpdateNeeded(
        phoneVersionCode: Int?,
        phoneBuild: String?,
        bundledVersionCode: Int = SetupConfig.bundledAppVersionCode,
        bundledBuild: String? = SetupConfig.bundledAppBuild
    ) -> Bool {
        guard let code = phoneVersionCode, code > 0 else { return false }
        if code < bundledVersionCode { return true }
        if code == bundledVersionCode, let bundledBuild {
            return phoneBuild != bundledBuild
        }
        return false
    }

    var isPhoneUpdateAvailable: Bool {
        Self.isPhoneUpdateNeeded(phoneVersionCode: device.phoneAppVersionCode, phoneBuild: device.phoneAppBuild)
    }

    /// Called from CB07 telemetry. Compares the version and build tag the phone
    /// reports with the APK bundled in this Mac build and updates once per build.
    func maybeAutoUpdatePhoneApp() {
        guard autoUpdatePhoneApp, link.isGattConnected else { return }
        guard let code = device.phoneAppVersionCode, isPhoneUpdateAvailable else { return }
        let key = "\(code)-\(device.phoneAppBuild ?? "none")"
        guard !onDemand.isOnDemandAdbBusy, onDemand.pendingUpdateKey != key else { return }
        onDemand.pendingUpdateKey = key
        let currentTag = device.phoneAppBuild ?? "legacy"
        let targetTag = SetupConfig.bundledAppBuild ?? "bundled"
        appendLog(
            "Android app \(code) [\(currentTag)] differs from \(SetupConfig.bundledAppVersionCode) [\(targetTag)] · updating over On-Demand ADB"
        )
        Task { @MainActor in
            await self.updatePhoneApp()
        }
    }

    /// Installs the bundled APK and restores the permissions the phone app needs,
    /// all inside one on-demand ADB session.
    @MainActor
    func updatePhoneApp() async {
        guard !onDemand.isOnDemandAdbBusy else { return }
        onDemand.phoneUpdateState = .updating("Preparing the update…")
        do {
            let apkPath = try await verifiedReleaseAPK()
            try await runOnDemandAdb(
                label: "Android app update",
                onPhase: { [weak self] phase in
                    self?.onDemand.phoneUpdateState = .updating(phase)
                }
            ) { [weak self] serial in
                guard let self else { return }
                self.onDemand.phoneUpdateState = .updating("Installing version \(SetupConfig.bundledAppVersionName)…")
                _ = try await self.adb.installApp(atPath: apkPath, serial: serial)

                self.onDemand.phoneUpdateState = .updating("Restoring Android access…")
                _ = await self.adb.grantAppAccess(serial: serial)
            }
            if !link.isGattConnected && link.wantsLiveLink {
                // Cancel any stale backoff/timeout probe that ran while the APK
                // was installing and catch the freshly started phone immediately.
                link.forceReconnectSmartLink()
            }
            onDemand.phoneUpdateState = .updated
            appendLog("Android app updated · \(SetupConfig.bundledAppVersionName)")
        } catch {
            onDemand.phoneUpdateState = .failed(error.localizedDescription)
            appendLog("Android app update failed · \(error.localizedDescription)")
        }
    }

    // MARK: - Session

    /// Opens ADB over the Bluetooth link (or reuses an already-connected Mac ADB
    /// endpoint matching this phone's Wi-Fi IP), runs `task`, and closes only
    /// sessions that this app opened.
    @MainActor
    func runOnDemandAdb(
        label: String,
        onPhase: @escaping (String) -> Void = { _ in },
        task: @escaping (String) async throws -> Void
    ) async throws {
        guard !onDemand.isOnDemandAdbBusy else { throw OnDemandAdbError.busy }
        onDemand.isOnDemandAdbBusy = true
        var keepAdbAfterTask = false
        defer { onDemand.isOnDemandAdbBusy = false }

        onPhase("Connecting to the phone…")
        if !link.isGattConnected {
            appendLog("on-demand adb · linking over Bluetooth")
            let linked = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                ble.ensureAdaptiveLink(timeout: 12) { continuation.resume(returning: $0) }
            }
            guard linked else { throw OnDemandAdbError.linkUnavailable }
        }

        if !device.isAdbConnected {
            _ = await syncExternalAdbConnection(startDaemonIfNeeded: false)
        }

        // An ADB link the user already keeps open is reused as-is; only a task
        // that needs ADB asks the phone for a port over Bluetooth.
        var activeEndpoint: Endpoint
        if device.isAdbConnected, let existing = endpoint, existing.hasAdb,
           await adb.isReady(serial: existing.address) {
            activeEndpoint = existing
            keepAdbAfterTask = true
            appendLog("on-demand adb · \(label) · reusing \(existing.address)")
        } else {
            if device.isAdbConnected, let existing = endpoint, existing.hasAdb {
                appendLog("on-demand adb · \(label) · reused endpoint is offline")
            }
            var startedHere = false
            do {
                activeEndpoint = try await openAdbTransport(
                    label: label,
                    onPhase: onPhase,
                    onStartedAdb: { startedHere = true }
                )
            } catch {
                if startedHere, !device.isAdbConnected {
                    await closeAdbSession(endpoint, waitForGattSeconds: 0, logPrefix: "on-demand adb")
                }
                throw error
            }
        }

        device.isAdbConnected = true
        device.isAdbConnecting = false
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
    /// Shared by on-demand tasks and the local CLI control path.
    @MainActor
    func openAdbTransport(
        label: String,
        onPhase: @escaping (String) -> Void,
        onStartedAdb: () -> Void
    ) async throws -> Endpoint {
        onPhase("Opening a temporary ADB session…")
        var candidate = try await requestAdbEndpointForTask()
        onStartedAdb()
        device.hasStartedAdb = true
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
    /// Shared by on-demand tasks and the local CLI control path.
    func requestAdbEndpointForTask() async throws -> Endpoint {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Endpoint, Error>) in
            ble.requestAdbPort(timeout: device.adbPortBleTimeout) { [weak self] result in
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

    @MainActor
    private func closeOnDemandAdb(_ ep: Endpoint, wasConnected: Bool) async {
        // Leave the user's own session alone only while it still answers.
        // The cached flag can stay true after an install killed the transport.
        if wasConnected, await adb.isReady(serial: ep.address) {
            return
        }
        await closeAdbSession(ep, waitForGattSeconds: device.adbPortBleTimeout, logPrefix: "on-demand adb")
    }

    // MARK: - Bundled APK

    private func verifiedReleaseAPK() async throws -> String {
        guard let path = setup.apkPath, FileManager.default.fileExists(atPath: path) else {
            throw OnDemandAdbError.apkMissing
        }
        if SetupConfig.isBundledAPK(path: path) {
            return path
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
        ("overlay", "Display over other apps"),
        ("shizuku", "Shizuku"),
        ("battery", "Battery unrestricted"),
        ("media", "Photos"),
    ]

    var missingPhonePermissions: [String] {
        Self.phonePermissionLabels
            .filter { device.phonePermissions[$0.key] == false }
            .map(\.label)
    }
}
