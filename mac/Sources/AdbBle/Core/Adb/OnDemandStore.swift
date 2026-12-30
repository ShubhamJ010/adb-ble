import Foundation
import Observation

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
@Observable
final class OnDemandStore {
    struct Dependencies {
        let adb: AdbRunning
        let apkPath: () -> String?
        let autoUpdatePhoneApp: () -> Bool
        let isGattConnected: () -> Bool
        let wantsLiveLink: () -> Bool
        let forceReconnectSmartLink: () -> Void
        let phoneAppVersionCode: () -> Int?
        let phoneAppBuild: () -> String?
        let phonePermissions: () -> [String: Bool]
        let isAdbConnected: () -> Bool
        let setAdbConnected: (Bool) -> Void
        let setAdbConnecting: (Bool) -> Void
        let setHasStartedAdb: (Bool) -> Void
        let adbPortBleTimeout: () -> TimeInterval
        let endpoint: () -> Endpoint?
        let setEndpoint: (Endpoint?) -> Void
        let ensureAdaptiveLink: (TimeInterval, @escaping (Bool) -> Void) -> Void
        let reportAdbConnectionState: (Bool) -> Void
        let requestAdbPort: (TimeInterval, @escaping (Result<(ip: String?, port: Int), Error>) -> Void) -> Void
        let syncExternalAdbConnection: (Bool) async -> Bool
        let closeAdbSession: (Endpoint?, TimeInterval, String) async -> Void
        let log: (String) -> Void
    }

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

    var phoneUpdateState: PhoneUpdateState = .idle
    var isOnDemandAdbBusy = false
    var pendingUpdateKey: String?
    @ObservationIgnored private var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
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
        Self.isPhoneUpdateNeeded(
            phoneVersionCode: dependencies?.phoneAppVersionCode(),
            phoneBuild: dependencies?.phoneAppBuild()
        )
    }

    /// Called from CB07 telemetry. Compares the version and build tag the phone
    /// reports with the APK bundled in this Mac build and updates once per build.
    func maybeAutoUpdatePhoneApp() {
        guard let dependencies,
              dependencies.autoUpdatePhoneApp(),
              dependencies.isGattConnected() else { return }
        guard let code = dependencies.phoneAppVersionCode(), isPhoneUpdateAvailable else { return }
        let key = "\(code)-\(dependencies.phoneAppBuild() ?? "none")"
        guard !isOnDemandAdbBusy, pendingUpdateKey != key else { return }
        pendingUpdateKey = key
        let currentTag = dependencies.phoneAppBuild() ?? "legacy"
        let targetTag = SetupConfig.bundledAppBuild ?? "bundled"
        dependencies.log(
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
        guard let dependencies, !isOnDemandAdbBusy else { return }
        phoneUpdateState = .updating("Preparing the update…")
        do {
            let apkPath = try await verifiedReleaseAPK(dependencies: dependencies)
            try await runOnDemandAdb(
                label: "Android app update",
                onPhase: { [weak self] phase in
                    self?.phoneUpdateState = .updating(phase)
                }
            ) { [weak self] serial in
                guard let self else { return }
                self.phoneUpdateState = .updating("Installing version \(SetupConfig.bundledAppVersionName)…")
                _ = try await dependencies.adb.installApp(atPath: apkPath, serial: serial)

                self.phoneUpdateState = .updating("Restoring Android access…")
                _ = await dependencies.adb.grantAppAccess(serial: serial)
            }
            if !dependencies.isGattConnected() && dependencies.wantsLiveLink() {
                // Cancel any stale backoff/timeout probe that ran while the APK
                // was installing and catch the freshly started phone immediately.
                dependencies.forceReconnectSmartLink()
            }
            phoneUpdateState = .updated
            dependencies.log("Android app updated · \(SetupConfig.bundledAppVersionName)")
        } catch {
            phoneUpdateState = .failed(error.localizedDescription)
            dependencies.log("Android app update failed · \(error.localizedDescription)")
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
        guard let dependencies else { throw OnDemandAdbError.linkUnavailable }
        guard !isOnDemandAdbBusy else { throw OnDemandAdbError.busy }
        isOnDemandAdbBusy = true
        var keepAdbAfterTask = false
        defer { isOnDemandAdbBusy = false }

        onPhase("Connecting to the phone…")
        if !dependencies.isGattConnected() {
            dependencies.log("on-demand adb · linking over Bluetooth")
            let linked = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                dependencies.ensureAdaptiveLink(12) { continuation.resume(returning: $0) }
            }
            guard linked else { throw OnDemandAdbError.linkUnavailable }
        }

        if !dependencies.isAdbConnected() {
            _ = await dependencies.syncExternalAdbConnection(false)
        }

        var activeEndpoint: Endpoint
        if dependencies.isAdbConnected(), let existing = dependencies.endpoint(), existing.hasAdb,
           await dependencies.adb.isReady(serial: existing.address) {
            activeEndpoint = existing
            keepAdbAfterTask = true
            dependencies.log("on-demand adb · \(label) · reusing \(existing.address)")
        } else {
            if dependencies.isAdbConnected(), let existing = dependencies.endpoint(), existing.hasAdb {
                dependencies.log("on-demand adb · \(label) · reused endpoint is offline")
            }
            var startedHere = false
            do {
                activeEndpoint = try await openAdbTransport(
                    label: label,
                    onPhase: onPhase,
                    onStartedAdb: { startedHere = true }
                )
            } catch {
                if startedHere, !dependencies.isAdbConnected() {
                    await dependencies.closeAdbSession(dependencies.endpoint(), 0, "on-demand adb")
                }
                throw error
            }
        }

        dependencies.setAdbConnected(true)
        dependencies.setAdbConnecting(false)
        dependencies.reportAdbConnectionState(true)

        onPhase("Running \(label)…")
        do {
            try await task(activeEndpoint.address)
        } catch {
            onPhase("Finishing the ADB session…")
            await closeOnDemandAdb(activeEndpoint, wasConnected: keepAdbAfterTask, dependencies: dependencies)
            throw error
        }
        onPhase("Finishing the ADB session…")
        await closeOnDemandAdb(activeEndpoint, wasConnected: keepAdbAfterTask, dependencies: dependencies)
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
        guard let dependencies else { throw OnDemandAdbError.linkUnavailable }
        onPhase("Opening a temporary ADB session…")
        var candidate = try await requestAdbEndpointForTask()
        onStartedAdb()
        dependencies.setHasStartedAdb(true)
        dependencies.setEndpoint(candidate)
        dependencies.log("on-demand adb · \(label) · \(candidate.address)")
        do {
            _ = try await dependencies.adb.connect(to: candidate)
        } catch {
            candidate = try await requestAdbEndpointForTask()
            dependencies.setEndpoint(candidate)
            _ = try await dependencies.adb.connect(to: candidate)
        }
        return candidate
    }

    /// Asks the phone for its current wireless ADB endpoint over CB04.
    /// Shared by on-demand tasks and the local CLI control path.
    func requestAdbEndpointForTask() async throws -> Endpoint {
        guard let dependencies else { throw OnDemandAdbError.linkUnavailable }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Endpoint, Error>) in
            dependencies.requestAdbPort(dependencies.adbPortBleTimeout()) { result in
                switch result {
                case .success(let info):
                    let ip = info.ip ?? dependencies.endpoint()?.ip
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
    private func closeOnDemandAdb(_ ep: Endpoint, wasConnected: Bool, dependencies: Dependencies) async {
        // Leave the user's own session alone only while it still answers.
        // The cached flag can stay true after an install killed the transport.
        if wasConnected, await dependencies.adb.isReady(serial: ep.address) {
            return
        }
        await dependencies.closeAdbSession(ep, dependencies.adbPortBleTimeout(), "on-demand adb")
    }

    // MARK: - Bundled APK

    private func verifiedReleaseAPK(dependencies: Dependencies) async throws -> String {
        guard let path = dependencies.apkPath(), FileManager.default.fileExists(atPath: path) else {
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
        let perms = dependencies?.phonePermissions() ?? [:]
        return Self.phonePermissionLabels
            .filter { perms[$0.key] == false }
            .map(\.label)
    }
}
