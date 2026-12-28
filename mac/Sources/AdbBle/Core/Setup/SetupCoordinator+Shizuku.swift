import Foundation
import Observation

extension SetupCoordinator {
    @MainActor
    func runShizukuSetup(serial requestedSerial: String? = nil) async -> ShizukuSetupOutcome {
        onAdbUsed?()
        guard adb.hasExecutable else {
            return .failure(
                code: "adb_missing",
                message: "adb not found — install platform-tools or set $ADB",
                next: ["Install Android platform-tools, then run adbble shizuku again."]
            )
        }
        let listed = await adb.listDevices()
        let ready = listed.filter(\.isReady)
        let target: AdbDevice
        switch resolveShizukuTarget(serial: requestedSerial, listed: listed, ready: ready) {
        case .resolved(let resolved):
            target = resolved
        case .rejected(let outcome):
            return outcome
        }
        let installResult = await installAndStartShizuku(target)
        let alreadyInstalled: Bool
        let version: String
        let started: Bool
        let startNote: String?
        switch installResult {
        case .failed(let outcome):
            return outcome
        case .started(let installed, let resolvedVersion, let didStart, let note):
            alreadyInstalled = installed
            version = resolvedVersion
            started = didStart
            startNote = note
        }
        let message: String
        let next: [String]
        if started {
            message = alreadyInstalled ? "Shizuku is running." : "Shizuku \(version) installed and started."
            next = [
                "Open Shizuku on the phone and allow AdbBle if it asks.",
                "adbble status"
            ]
        } else {
            let detail = startNote.map { " (\($0))" } ?? ""
            message = alreadyInstalled
                ? "Shizuku is installed but did not start.\(detail)"
                : "Shizuku \(version) installed, but it did not start.\(detail)"
            next = [
                "Open Shizuku on the phone and start it with Wireless debugging (recommended) or USB debugging, then allow AdbBle.",
                "If it still fails, run the start command shown in Shizuku's 'View command' screen over ADB.",
                "Then adbble status"
            ]
        }
        let result = ShizukuSetupResult(
            installed: true,
            alreadyInstalled: alreadyInstalled,
            started: started,
            version: version,
            message: message,
            next: next
        )
        return ShizukuSetupOutcome(ok: true, code: nil, message: message, next: next, result: result)
    }
    private enum ShizukuInstallResult {
        case failed(ShizukuSetupOutcome)
        case started(alreadyInstalled: Bool, version: String, started: Bool, note: String?)
    }

    private func installAndStartShizuku(_ target: AdbDevice) async -> ShizukuInstallResult {
        let alreadyInstalled = await adb.isPackageInstalled(ShizukuInstaller.package, serial: target.serial)
        var version = "installed"
        if !alreadyInstalled {
            let download: ShizukuInstaller.Download
            do {
                download = try await shizukuDownloader()
            } catch {
                return .failed(.failure(
                    code: "shizuku_download_failed",
                    message: "Could not download the Shizuku fork: \(error.localizedDescription)",
                    next: [
                        "Check the internet connection, then retry adbble shizuku.",
                        "Or download the APK from \(ShizukuInstaller.forkPageURL.absoluteString), install it with 'adb -s \(target.serial) install <apk>', then rerun adbble shizuku."
                    ]
                ))
            }
            version = download.version
            do {
                _ = try await adb.installApp(atPath: download.path, serial: target.serial)
            } catch {
                return .failed(.failure(
                    code: "shizuku_install_failed",
                    message: "Shizuku install failed: \(error.localizedDescription)",
                    next: [
                        "If another Shizuku build is installed, uninstall it on the phone: adb -s \(target.serial) uninstall \(ShizukuInstaller.package)",
                        "Then retry adbble shizuku."
                    ]
                ))
            }
        }
        _ = try? await adb.shell(
            ["pm", "grant", SetupConfig.package, ShizukuInstaller.permission],
            serial: target.serial
        )
        var started = false
        var startNote: String?
        do {
            let output = try await adb.shell([ShizukuInstaller.startScript], serial: target.serial)
            started = output.contains("exit with 0") || output.contains("starting server")
                || output.localizedCaseInsensitiveContains("existing shizuku")
        } catch {
            startNote = error.localizedDescription
        }
        return .started(
            alreadyInstalled: alreadyInstalled, version: version, started: started, note: startNote
        )
    }


    /// Done-step button: downloads/installs/starts Shizuku on the attached phone.
    @MainActor
    func installShizuku() async {
        guard !shizukuActivity.isWorking else { return }
        guard let device = attachedDevice else {
            shizukuActivity = .failure("No phone is attached over ADB.")
            return
        }
        shizukuActivity = .working("Installing Shizuku…")
        let outcome = await runShizukuSetup(serial: device.serial)
        if outcome.ok, let result = outcome.result {
            hasShizukuManagerInstalled = true
            if result.started {
                shizukuActivity = .success(result.message)
            } else {
                shizukuActivity = .failure(result.next.first ?? result.message)
            }
        } else {
            let suffix = outcome.next.first.map { " \($0)" } ?? ""
            shizukuActivity = .failure(outcome.message + suffix)
        }
    }

    private enum ShizukuTargetResolution {
        case resolved(AdbDevice)
        case rejected(ShizukuSetupOutcome)
    }

    private func resolveShizukuTarget(
        serial requestedSerial: String?,
        listed: [AdbDevice],
        ready: [AdbDevice]
    ) -> ShizukuTargetResolution {
        if let requestedSerial, !requestedSerial.isEmpty {
            guard let found = listed.first(where: { $0.serial == requestedSerial }) else {
                return .rejected(.failure(
                    code: "device_not_found",
                    message: "No ADB device with serial '\(requestedSerial)'.",
                    next: [
                        "Run 'adb devices -l' to see attached serials.",
                        "Connect the phone, then retry adbble shizuku --serial <serial>."
                    ]
                ))
            }
            guard found.isReady else {
                let blocked = deviceNotReady(found)
                return .rejected(.failure(
                    code: blocked.code ?? "device_offline", message: blocked.message, next: blocked.next
                ))
            }
            return .resolved(found)
        }
        if ready.count == 1 { return .resolved(ready[0]) }
        if ready.count > 1 {
            let list = ready.map { "\($0.serial) (\($0.displayName))" }.joined(separator: ", ")
            return .rejected(.failure(
                code: "multiple_devices",
                message: "Multiple phones attached: \(list).",
                next: ["Pass --serial <serial> to choose the target phone, then rerun adbble shizuku."]
            ))
        }
        if let blocked = listed.first(where: { $0.needsApproval || $0.isOffline }) {
            let outcome = deviceNotReady(blocked)
            return .rejected(.failure(
                code: outcome.code ?? "device_offline", message: outcome.message, next: outcome.next
            ))
        }
        return .rejected(.failure(
            code: "no_device",
            message: "No Android phone is attached over ADB.",
            next: [
                "Connect the phone over USB with debugging on, or run adbble --setup --connect <ip:port> first.",
                "Approve the debugging prompt on the phone, then rerun adbble shizuku."
            ]
        ))
    }

}
