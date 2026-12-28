import Foundation
import Observation

extension SetupCoordinator {
    @MainActor
    func runCLI(
        intent: SetupIntent,
        serial requestedSerial: String? = nil,
        pairAddress: String? = nil,
        pairCode: String? = nil,
        connectAddress: String? = nil,
        preferences: PhonePreferences,
        confirm: Bool,
        withShizuku: Bool = false
    ) async -> SetupCLIOutcome {
        onAdbUsed?()
        guard adb.hasExecutable else {
            return .failure(
                code: "adb_missing",
                message: "adb not found — install platform-tools or set $ADB",
                next: ["Install Android platform-tools, then run adbble --setup again."]
            )
        }
        if let failure = await pairAndConnectCLI(pairAddress: pairAddress, pairCode: pairCode, connectAddress: connectAddress) {
            return failure
        }
        let target: AdbDevice
        switch await resolveCLITarget(intent: intent, requestedSerial: requestedSerial) {
        case .success(let device): target = device
        case .failure(let error): return error.outcome
        }
        if let failure = validateCLITargetAndAPK(target: target, intent: intent, confirm: confirm) {
            return failure
        }
        guard let path = apkPath else {
            return .failure(
                code: "apk_missing",
                message: "The bundled Android app is missing.",
                next: ["Run 'make android', then 'make install' on the Mac build, then retry adbble --setup."]
            )
        }
        if let failure = await verifyAPKForCLI(path: path) { return failure }
        var warnings: [String] = []
        if let failure = await installAPKForCLI(path: path, target: target, intent: intent, warnings: &warnings) {
            return failure
        }
        let permissionsFailed = await adb.grantAppAccess(serial: target.serial)
        if let failure = await writePairTokenForCLI(serial: target.serial) { return failure }
        let preferenceResults = await applyCLIPreferences(preferences, serial: target.serial, warnings: &warnings)
        let registeredDevice = await registerCLIDevice(target)
        let (next, shizukuResult) = await finishCLIShizukuStep(
            intent: intent, serial: target.serial, withShizuku: withShizuku, warnings: &warnings
        )
        let message = "\(target.displayName) is ready. Android app \(SetupConfig.bundledAppVersionName) is installed and linked."
        let result = SetupCLIResult(
            completed: true, step: "done", intent: intent.cliValue,
            device: SetupCLIResult.Device(
                serial: registeredDevice.serial, name: registeredDevice.displayName,
                model: registeredDevice.model ?? "", identity: registeredDevice.identity, registered: true
            ),
            installed: true, versionCode: SetupConfig.bundledAppVersionCode,
            versionName: SetupConfig.bundledAppVersionName, permissionsFailed: permissionsFailed,
            preferences: preferenceResults, warnings: warnings, message: message,
            next: next, shizuku: shizukuResult
        )
        return SetupCLIOutcome(ok: true, code: nil, message: message, next: next, result: result)
    }

    private struct CLIOutcomeError: Error { let outcome: SetupCLIOutcome }

    @MainActor
    private func pairAndConnectCLI(pairAddress: String?, pairCode: String?, connectAddress: String?) async -> SetupCLIOutcome? {
        if pairAddress != nil || pairCode != nil {
            guard let pairAddress, let pairCode, !pairAddress.isEmpty, !pairCode.isEmpty else {
                return .failure(
                    code: "invalid_params", message: "Provide both --pair <ip:port> and --code <6-digit code>",
                    next: ["adbble --setup --pair <ip:port> --code <code> [--connect <ip:port>]", "adbble --setup --connect <ip:port>"]
                )
            }
            guard let endpoint = Endpoint(address: pairAddress), endpoint.isUsable else {
                return .failure(
                    code: "invalid_params",
                    message: "Pairing address must be <ip>:<port> from the phone's Wireless debugging screen.",
                    next: ["Open Wireless debugging on the phone and copy the pairing IP:port and 6-digit code.", "adbble --setup --pair <ip:port> --code <code>"]
                )
            }
            do { _ = try await adb.pair(endpoint: endpoint, code: pairCode) } catch {
                return .failure(
                    code: "pair_failed", message: "Pairing failed: \(error.localizedDescription)",
                    next: ["Check the pairing IP:port and 6-digit code on the phone's Wireless debugging screen, then retry."]
                )
            }
        }
        guard let connectAddress else { return nil }
        guard let endpoint = Endpoint(address: connectAddress), endpoint.isUsable else {
            return .failure(
                code: "invalid_params",
                message: "Connect address must be <ip>:<port> from the phone's Wireless debugging screen.",
                next: ["adbble --setup --connect <ip:port>"]
            )
        }
        do { _ = try await adb.connect(to: endpoint) } catch {
            return .failure(
                code: "connect_failed", message: "Connect failed: \(error.localizedDescription)",
                next: ["Check the Wireless debugging IP:port and that phone and Mac share Wi-Fi, then retry adbble --setup --connect <ip:port>."]
            )
        }
        return nil
    }

    @MainActor
    private func resolveCLITarget(intent: SetupIntent, requestedSerial: String?) async -> Result<AdbDevice, CLIOutcomeError> {
        var listed = await adb.listDevices()
        for index in listed.indices where listed[index].isReady {
            let serial = listed[index].serial
            if let cached = hardwareIds[serial] {
                listed[index].hardwareId = cached
            } else if let resolved = await adb.hardwareIdentifier(serial: serial) {
                hardwareIds[serial] = resolved
                listed[index].hardwareId = resolved
            }
        }
        migrateRegistryRecords(for: listed)
        let ready = listed.filter(\.isReady)
        if let requestedSerial, !requestedSerial.isEmpty {
            guard let found = listed.first(where: { $0.serial == requestedSerial }) else {
                return .failure(CLIOutcomeError(outcome: .failure(
                    code: "device_not_found", message: "No ADB device with serial '\(requestedSerial)'.",
                    next: ["Run 'adb devices -l' to see attached serials.", "Connect the phone (USB or 'adbble --setup --connect <ip:port>'), then retry."]
                )))
            }
            guard found.isReady else { return .failure(CLIOutcomeError(outcome: deviceNotReady(found))) }
            return .success(found)
        }
        let candidates = intent == .addPhone ? ready.filter { !isRegistered($0) } : ready
        if candidates.isEmpty {
            return .failure(CLIOutcomeError(outcome: noCLICandidateOutcome(intent: intent, ready: ready, listed: listed)))
        }
        if candidates.count > 1 {
            let list = candidates.map { "\($0.serial) (\($0.displayName))" }.joined(separator: ", ")
            return .failure(CLIOutcomeError(outcome: .failure(
                code: "multiple_devices", message: "Multiple phones attached: \(list).",
                next: ["Pass --serial <serial> to choose the target phone, then rerun adbble --setup."]
            )))
        }
        return .success(candidates[0])
    }

    private func noCLICandidateOutcome(intent: SetupIntent, ready: [AdbDevice], listed: [AdbDevice]) -> SetupCLIOutcome {
        if intent == .addPhone, !ready.isEmpty {
            let names = ready.map { "\($0.displayName) (\($0.serial))" }.joined(separator: ", ")
            return .failure(
                code: "already_setup", message: "This phone is already set up: \(names).",
                next: [
                    "To update the app and keep its data: adbble --setup --intent update",
                    "To reinstall fresh: adbble --setup --intent reinstall --yes",
                    "To only install or start Shizuku: adbble shizuku --serial <serial>",
                    "To add a different phone: connect it over USB or use --connect <ip:port>."
                ]
            )
        }
        if let blocked = listed.first(where: { $0.needsApproval || $0.isOffline }) { return deviceNotReady(blocked) }
        return .failure(
            code: "no_device", message: "No Android phone is attached over ADB.",
            next: [
                "USB: connect the phone with a USB cable, turn on USB debugging in Developer options, and approve the prompt on the phone.",
                "Wireless first time: turn on Wireless debugging on the phone, then run adbble --setup --pair <pair-ip:port> --code <code> --connect <connect-ip:port>.",
                "Wireless already paired: run adbble --setup --connect <ip:port>.",
                "Then rerun adbble --setup."
            ]
        )
    }

    private func validateCLITargetAndAPK(target: AdbDevice, intent: SetupIntent, confirm: Bool) -> SetupCLIOutcome? {
        if intent == .addPhone, isRegistered(target) {
            return .failure(
                code: "already_setup", message: "\(target.displayName) (\(target.serial)) is already set up.",
                next: [
                    "To update the app and keep its data: adbble --setup --intent update --serial \(target.serial)",
                    "To reinstall fresh: adbble --setup --intent reinstall --yes --serial \(target.serial)",
                    "To only install or start Shizuku: adbble shizuku --serial \(target.serial)"
                ]
            )
        }
        if intent == .reinstall, !confirm {
            return .failure(
                code: "confirmation_required",
                message: "'setup --intent reinstall' removes the phone app before reinstalling — retry with --yes to confirm",
                next: ["adbble --setup --intent reinstall --yes"]
            )
        }
        guard let path = apkPath, FileManager.default.fileExists(atPath: path) else {
            return .failure(
                code: "apk_missing", message: "The bundled Android app is missing.",
                next: ["Run 'make android', then 'make install' on the Mac build, then retry adbble --setup."]
            )
        }
        return nil
    }

    private func verifyAPKForCLI(path: String) async -> SetupCLIOutcome? {
        guard !SetupConfig.isBundledAPK(path: path) else { return nil }
        do {
            guard try await apkVerifier(URL(fileURLWithPath: path)) else {
                return .failure(
                    code: "bad_signature", message: "This APK is signed by a different key.",
                    next: ["Rebuild the bundled APK with the pinned release key: make android, then make install."]
                )
            }
            return nil
        } catch {
            return .failure(
                code: "bad_signature", message: "The APK signature could not be verified: \(error.localizedDescription)",
                next: ["Rebuild the bundled APK with the pinned release key: make android, then make install."]
            )
        }
    }

    private func installAPKForCLI(path: String, target: AdbDevice, intent: SetupIntent, warnings: inout [String]) async -> SetupCLIOutcome? {
        if intent == .reinstall {
            do { _ = try await adb.uninstallApp(SetupConfig.package, serial: target.serial) } catch {
                warnings.append("Uninstall reported: \(error.localizedDescription)")
            }
        }
        do { _ = try await adb.installApp(atPath: path, serial: target.serial) } catch {
            let message = error.localizedDescription
            if message.localizedCaseInsensitiveContains("UPDATE_INCOMPATIBLE") {
                return .failure(
                    code: "signature_mismatch",
                    message: "A copy signed with another key is already installed on \(target.displayName).",
                    next: ["Run 'adbble --setup --intent reinstall --yes' to replace it (erases the phone app's settings)."]
                )
            }
            return .failure(
                code: "install_failed", message: "Install failed: \(message)",
                next: ["Check the phone connection and debugging approval, then retry adbble --setup."]
            )
        }
        return nil
    }

    @MainActor
    private func writePairTokenForCLI(serial: String) async -> SetupCLIOutcome? {
        do {
            _ = try await adb.shell(pairTokenCommand, serial: serial)
            onPairTokenWritten?()
            return nil
        } catch {
            return .failure(
                code: "pair_token_failed",
                message: "The Mac pair token could not be written: \(error.localizedDescription)",
                next: ["Check the phone connection, then retry adbble --setup."]
            )
        }
    }

    private func applyCLIPreferences(_ preferences: PhonePreferences, serial: String, warnings: inout [String]) async -> [String: String] {
        var preferenceResults: [String: String] = [:]
        for option in PhoneOption.allCases {
            guard preferences.isEnabled(option) else { preferenceResults[option.rawValue] = "skipped"; continue }
            if option == .pinQuickTile, await isTilePinned(serial: serial) {
                preferenceResults[option.rawValue] = "already_pinned"
                continue
            }
            do {
                _ = try await adb.shell(command(for: option, enabled: true), serial: serial)
                preferenceResults[option.rawValue] = "applied"
            } catch {
                preferenceResults[option.rawValue] = "failed"
                if option != .pinQuickTile { warnings.append("\(option.title) failed: \(error.localizedDescription)") }
            }
        }
        return preferenceResults
    }

    @MainActor
    private func registerCLIDevice(_ target: AdbDevice) async -> AdbDevice {
        var registeredDevice = target
        if registeredDevice.hardwareId == nil, let resolved = await adb.hardwareIdentifier(serial: target.serial) {
            hardwareIds[target.serial] = resolved
            registeredDevice.hardwareId = resolved
        }
        register(registeredDevice)
        return registeredDevice
    }

    @MainActor
    private func finishCLIShizukuStep(
        intent: SetupIntent, serial: String, withShizuku: Bool, warnings: inout [String]
    ) async -> ([String], ShizukuSetupResult?) {
        var next = intent == .addPhone ? ["adbble status", "adbble adb connect"] : ["adbble status"]
        if withShizuku {
            let shizuku = await runShizukuSetup(serial: serial)
            if let result = shizuku.result {
                next.insert(contentsOf: result.next, at: 0)
                return (next, result)
            }
            warnings.append("Shizuku: \(shizuku.message)")
            next.insert(contentsOf: shizuku.next, at: 0)
        } else if !(await adb.isPackageInstalled(ShizukuInstaller.package, serial: serial)) {
            next.insert("For wireless ADB wake, install Shizuku (recommended thedjchi fork): adbble shizuku --serial \(serial)", at: 0)
        }
        return (next, nil)
    }

    func deviceNotReady(_ device: AdbDevice) -> SetupCLIOutcome {
        if device.needsApproval {
            return .failure(
                code: "device_unauthorized",
                message: "\(device.displayName) (\(device.serial)) is waiting for debugging approval.",
                next: [
                    "Unlock the phone and approve the 'Allow USB debugging' prompt.",
                    "Then rerun adbble --setup."
                ]
            )
        }
        return .failure(
            code: "device_offline",
            message: "\(device.displayName) (\(device.serial)) is offline.",
            next: [
                "Reconnect the USB cable or re-enable wireless debugging, then rerun adbble --setup.",
                "Wireless: adbble --setup --connect <ip:port>"
            ]
        )
    }

    /// Installs (when missing) and starts the recommended Shizuku fork over ADB.
    /// Never touches UI state; `installShizuku` below is the Done-step wrapper.
}
