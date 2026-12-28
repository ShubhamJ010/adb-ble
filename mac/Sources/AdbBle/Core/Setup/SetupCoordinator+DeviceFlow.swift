import Foundation
import Observation

extension SetupCoordinator {
    @MainActor
    func refreshDevices() async {
        guard adb.hasExecutable, !isChecking else { return }
        onAdbUsed?()
        isChecking = true
        defer { isChecking = false }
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
        let activeSerials = Set(listed.filter(\.isReady).map(\.serial))
        hardwareIds = hardwareIds.filter { activeSerials.contains($0.key) }
        devices = listed
        migrateRegistryRecords(for: listed)
    }

    @MainActor
    func pairWireless() async {
        guard !activity.isWorking else { return }
        let address = wirelessPairAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = wirelessPairCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpoint = Endpoint(address: address), endpoint.isUsable else {
            activity = .failure("Enter pairing IP:port from the phone's Wireless debugging screen.")
            return
        }
        guard !code.isEmpty else {
            activity = .failure("Enter the 6-digit pairing code shown on the phone.")
            return
        }
        activity = .working("Pairing with \(endpoint.address)…")
        onAdbUsed?()
        do {
            _ = try await adb.pair(endpoint: endpoint, code: code)
            wirelessPairCode = ""
            if wirelessConnectAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                wirelessConnectAddress = "\(endpoint.ip):"
            }
            activity = .success("Paired. Now enter the Wireless debugging IP:port below to connect.")
        } catch {
            activity = .failure(error.localizedDescription)
        }
    }

    @MainActor
    func connectWireless() async {
        guard !activity.isWorking else { return }
        let address = wirelessConnectAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpoint = Endpoint(address: address), endpoint.isUsable else {
            activity = .failure("Enter the IP:port shown on the Wireless debugging screen.")
            return
        }
        activity = .working("Connecting to \(endpoint.address)…")
        onAdbUsed?()
        do {
            _ = try await adb.connect(to: endpoint)
            await refreshDevices()
            if let connected = readyDevices.first(where: { $0.serial == endpoint.address }) {
                selectDevice(connected)
                showAddNewConnection = false
                activity = .success("Connected to \(endpoint.address).")
            } else if attachedDevice != nil {
                activity = .success("Connected to \(endpoint.address).")
            } else {
                activity = .failure("Connected, waiting for ADB authorization on the phone.")
            }
        } catch {
            activity = .failure(error.localizedDescription)
        }
    }

    // MARK: APK

    func chooseAPK(_ url: URL) {
        guard url.pathExtension.lowercased() == "apk" else { return }
        apkPath = url.path
        syncBundledSignerState()
        needsReplace = false
        activity = .idle
    }

    func syncBundledSignerState() {
        if let apkPath, SetupConfig.isBundledAPK(path: apkPath) {
            signerMatches = true
            signerDigest = SetupConfig.releaseSignerSHA256
        } else {
            signerMatches = nil
            signerDigest = nil
        }
    }

    static func resolveAPKPath() -> String? {
        var candidates: [String] = []
        if let override = ProcessInfo.processInfo.environment["ADBBLE_APK"] {
            candidates.append(override)
        }
        // The signed release APK ships inside the app bundle.
        if let bundle = Bundle.main.resourceURL?.path {
            candidates.append(bundle + "/adb-ble.apk")
        }
        candidates.append(FileManager.default.currentDirectoryPath + "/build/android/adb-ble.apk")
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    // MARK: Install

    /// Verifies the pinned signature, installs over ADB, then starts the daemon.
    @MainActor
    func install() async {
        guard !activity.isWorking else { return }
        guard let device = attachedDevice else {
            activity = .failure("No phone is attached over ADB.")
            return
        }
        guard let apkURL else {
            activity = .failure("The release APK was not found. Run make android, then make install.")
            return
        }

        if signerMatches != true {
            activity = .working("Checking the APK signature…")
            do {
                let digest = try await ApkSigner.certificateDigest(apkURL: apkURL)
                signerDigest = digest
                signerMatches = digest == SetupConfig.releaseSignerSHA256
            } catch {
                signerMatches = false
                activity = .failure(error.localizedDescription)
                return
            }
        }

        guard signerMatches == true else {
            activity = .failure("This APK is signed by a different key. Rebuild it with the pinned release key: make android, then make install.")
            return
        }

        if intent == .reinstall {
            activity = .working("Removing the installed app…")
            _ = try? await adb.uninstallApp(SetupConfig.package, serial: device.serial)
            isInstalled = false
        }

        activity = .working("Installing on \(device.displayName)…")
        do {
            _ = try await adb.installApp(atPath: apkURL.path, serial: device.serial)
        } catch {
            let message = error.localizedDescription
            needsReplace = message.localizedCaseInsensitiveContains("UPDATE_INCOMPATIBLE")
            activity = .failure(
                needsReplace
                    ? "A copy signed with another key is already installed. Replace it to continue."
                    : message
            )
            return
        }

        needsReplace = false
        isInstalled = true
        skippingInstall = false

        activity = .working("Granting phone permissions…")
        await grantPermissions(device)

        activity = .working("Starting the phone service…")
        _ = try? await adb.shell(
            ["am", "start-foreground-service", "-n", SetupConfig.serviceComponent],
            serial: device.serial
        )
        activity = .success("Installed on \(device.displayName).")
        step = .preferences
    }

    /// Uninstalls the phone app so the pinned build can replace a debug build.
    /// This erases the phone app's own settings.
    @MainActor
    func replaceInstalledApp() async {
        guard !activity.isWorking, let device = attachedDevice else { return }
        activity = .working("Removing the old app…")
        _ = try? await adb.uninstallApp(SetupConfig.package, serial: device.serial)
        needsReplace = false
        // `install` refuses to start while it thinks another install is running.
        activity = .idle
        await install()
    }

    // MARK: Pairing and phone settings

    /// Writes the pair token, applies the chosen phone settings, then records
    /// the phone as set up.
    @MainActor
    func applyPreferences() async {
        guard !isApplying else { return }
        guard let device = attachedDevice else {
            activity = .failure("No phone is attached over ADB.")
            return
        }
        isApplying = true
        defer { isApplying = false }

        pairResult = .working("Linking…")
        do {
            _ = try await adb.shell(pairTokenCommand, serial: device.serial)
            pairResult = .success("Linked")
            onPairTokenWritten?()
        } catch {
            pairResult = .failure(error.localizedDescription)
            activity = .failure("This Mac could not link to the phone. Check the ADB connection and retry.")
            return
        }

        for option in PhoneOption.allCases {
            guard preferences.isEnabled(option) else {
                preferenceResults[option] = .idle
                continue
            }
            if option == .pinQuickTile, await isTilePinned(serial: device.serial) {
                preferenceResults[option] = .success("Already pinned")
                continue
            }
            preferenceResults[option] = .working("Applying…")
            do {
                _ = try await adb.shell(command(for: option, enabled: true), serial: device.serial)
                preferenceResults[option] = .success("Applied")
            } catch {
                preferenceResults[option] = .failure(error.localizedDescription)
            }
        }

        var registeredDevice = device
        if registeredDevice.hardwareId == nil,
           let resolved = await adb.hardwareIdentifier(serial: device.serial) {
            hardwareIds[device.serial] = resolved
            registeredDevice.hardwareId = resolved
        }
        register(registeredDevice)
        // Pinning is best effort: some OEMs reject the statusbar command, and
        // that should not turn a finished setup into a warning.
        let anyFailure = preferenceResults.contains { option, result in
            guard option != .pinQuickTile else { return false }
            if case .failure = result { return true }
            return false
        }
        activity = anyFailure
            ? .failure("Some settings did not apply. You can retry from Settings.")
            : .success("Phone is ready.")
        step = .done
    }

    /// The QS list stores entries as `custom(<component>)`, so a substring
    /// match is enough and avoids a second add that some OEMs reject.
    func isTilePinned(serial: String) async -> Bool {
        guard let output = try? await adb.shell(
            ["settings", "get", "secure", "sysui_qs_tiles"],
            serial: serial
        ) else { return false }
        return output.contains(SetupConfig.tileComponent)
    }

    var pairTokenCommand: [String] {
        [
            "am", "start-foreground-service",
            "-n", SetupConfig.serviceComponent,
            "--es", "pair_token", PairToken.value,
        ]
    }

    func command(for option: PhoneOption, enabled: Bool) -> [String] {
        switch option {
        case .suppressCopiedPopup:
            return ["appops", "set", SetupConfig.systemUI, "TOAST_WINDOW", enabled ? "deny" : "default"]
        case .notificationAccess:
            return [
                "cmd", "notification",
                enabled ? "allow_listener" : "disallow_listener",
                SetupConfig.notifListener,
            ]
        case .batteryWhitelist:
            return [
                "cmd", "deviceidle", "whitelist",
                (enabled ? "+" : "-") + SetupConfig.package,
            ]
        case .pinQuickTile:
            // Adding is idempotent enough; never remove a tile the user placed.
            return ["cmd", "statusbar", "add-tile", SetupConfig.tileComponent]
        }
    }

    // MARK: Registry

    func forget(_ record: SetupDeviceRecord) {
        registry.removeAll { $0.identity == record.identity }
        saveRegistry()
    }

    /// Updates a paired phone's display name with the friendly Bluetooth name
    /// (e.g. "SJ's OnePlus 8T") while preserving its hardware model code.
    func updateFriendlyName(_ rawName: String, forIP ip: String?) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("Android") != .orderedSame else { return }
        var changed = false
        for index in registry.indices {
            let record = registry[index]
            let ipMatches = ip.flatMap { host in
                Endpoint(address: record.serial)?.ip == host
            } ?? false
            let singleModelOnly = registry.count == 1
                && (record.name.isEmpty || record.name.caseInsensitiveCompare(record.model) == .orderedSame)
            guard ipMatches || singleModelOnly else { continue }
            if record.name != trimmed {
                registry[index] = SetupDeviceRecord(
                    identity: record.identity,
                    serial: record.serial,
                    name: trimmed,
                    model: record.model,
                    pairedAt: record.pairedAt
                )
                changed = true
            }
        }
        if changed {
            saveRegistry()
        }
    }

}
