import Foundation
import Observation

extension SetupCoordinator {
    enum Activity: Equatable {
        case idle
        case working(String)
        case success(String)
        case failure(String)

        var message: String? {
            switch self {
            case .idle: return nil
            case .working(let text), .success(let text), .failure(let text): return text
            }
        }

        var isWorking: Bool {
            if case .working = self { return true }
            return false
        }
    }

    struct PhonePreferences: Equatable {
        var suppressCopiedPopup = false
        var notificationAccess = true
        var batteryWhitelist = true

        var pinQuickTile = true

        func isEnabled(_ option: PhoneOption) -> Bool {
            switch option {
            case .suppressCopiedPopup: return suppressCopiedPopup
            case .notificationAccess: return notificationAccess
            case .batteryWhitelist: return batteryWhitelist
            case .pinQuickTile: return pinQuickTile
            }
        }

        mutating func set(_ option: PhoneOption, _ value: Bool) {
            switch option {
            case .suppressCopiedPopup: suppressCopiedPopup = value
            case .notificationAccess: notificationAccess = value
            case .batteryWhitelist: batteryWhitelist = value
            case .pinQuickTile: pinQuickTile = value
            }
        }
    }

    // MARK: State

    var isAdbAvailable: Bool { adb.hasExecutable }

    var readyDevices: [AdbDevice] {
        devices.filter(\.isReady)
    }

    func isRegistered(_ device: AdbDevice) -> Bool {
        registry.contains { $0.matches(device) }
    }

    func hasHardwareIdentity(_ identity: String) -> Bool {
        registry.contains { $0.identity == identity }
    }

    /// Selected ready phone, or first unregistered ready phone when adding, else first ready phone.
    var attachedDevice: AdbDevice? {
        let ready = readyDevices
        if let selectedSerial, let match = ready.first(where: { $0.serial == selectedSerial }) {
            return match
        }
        if intent == .addPhone, let unregistered = ready.first(where: { !isRegistered($0) }) {
            return unregistered
        }
        return ready.first
    }

    /// A phone that is attached but waiting for the debugging prompt.
    var blockedDevice: AdbDevice? {
        devices.first { $0.needsApproval || $0.isOffline }
    }

    var attachedIsRegistered: Bool {
        guard let device = attachedDevice else { return false }
        return isRegistered(device)
    }

    var canContinueFromConnect: Bool {
        attachedDevice != nil && (!attachedIsRegistered || allowsRegisteredDevice)
    }

    var apkURL: URL? {
        apkPath.map { URL(fileURLWithPath: $0) }
    }

    var apkName: String {
        apkURL?.lastPathComponent ?? "adb-ble.apk"
    }

    var hasStoredAPK: Bool {
        guard let apkPath else { return false }
        return FileManager.default.fileExists(atPath: apkPath)
    }

    // MARK: Presentation

    /// Shows the wizard on first launch, before any phone is registered and
    /// before the user has closed it once.
    func startIfNeeded() {
        #if DEBUG
        guard !CommandLine.arguments.contains("--snapshot") else { return }
        #endif
        guard registry.isEmpty, !isPresented else { return }
        guard !defaults.bool(forKey: SetupConfig.onboardingDismissedKey) else { return }
        isPresented = true
        onPresent?()
    }

    var currentStepTitle: String {
        switch step {
        case .install: return intent.installTitle
        case .done: return intent.doneTitle
        default: return step.title
        }
    }

    /// Entry point from Settings: add a phone that is not registered yet.
    func presentAddPhone() {
        present(.addPhone, allowsRegistered: false)
    }

    /// Updates the installed app in place. Data and the pair token survive.
    func presentUpdate() {
        present(.update, allowsRegistered: true)
    }

    /// Re-runs the whole setup: remove the app, install the pinned build,
    /// link this Mac again, and re-apply the phone settings.
    func presentReinstall() {
        present(.reinstall, allowsRegistered: true)
    }

    func present(_ intent: SetupIntent, allowsRegistered: Bool) {
        resetFlow()
        self.intent = intent
        self.allowsRegisteredDevice = allowsRegistered
        step = .connect
        isPresented = true
        defaults.set(false, forKey: SetupConfig.onboardingDismissedKey)
        beginScan()
        onPresent?()
    }

    func dismiss() {
        pauseScan()
        isPresented = false
        if registry.isEmpty {
            defaults.set(true, forKey: SetupConfig.onboardingDismissedKey)
        }
        if !activity.isWorking {
            activity = .idle
        }
        onDismiss?()
    }

    /// Stops polling without losing the page. The popover calls this when it
    /// closes, so reopening resumes where the user left off.
    func pauseScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
    }

    func finish() {
        dismiss()
        step = .welcome
    }

    func back() {
        guard !activity.isWorking, !isApplying else { return }
        guard let previous = SetupStep(rawValue: step.rawValue - 1) else { return }
        activity = .idle
        step = previous
        if previous == .connect {
            beginScan()
        } else {
            pauseScan()
        }
    }

    func selectDevice(_ device: AdbDevice) {
        selectedSerial = device.serial
        if intent == .addPhone {
            allowsRegisteredDevice = false
        }
    }

    func goToConnect() {
        step = .connect
        activity = .idle
        beginScan()
    }

    func continueToInstall() {
        guard canContinueFromConnect else { return }
        activity = .idle
        isInstalled = false
        hasShizukuManagerInstalled = nil
        skippingInstall = false
        step = .install
        Task { await refreshInstalledState() }
    }

    /// Reads the phone's package list for both AdbBle and Shizuku indicators.
    @MainActor
    func refreshInstalledState() async {
        guard let device = attachedDevice else {
            isInstalled = false
            hasShizukuManagerInstalled = nil
            return
        }
        guard !isCheckingInstall else { return }
        isCheckingInstall = true
        isInstalled = await adb.isPackageInstalled(SetupConfig.package, serial: device.serial)
        var managerFound = false
        for package in SetupConfig.shizukuManagerPackages {
            if await adb.isPackageInstalled(package, serial: device.serial) {
                managerFound = true
                break
            }
            if let listed = try? await adb.shell(
                ["pm list packages \(package) 2>/dev/null"], serial: device.serial
            ) {
                let exact = "package:\(package)"
                let prefix = "package:\(package)."
                if listed.split(whereSeparator: \.isNewline).contains(where: { line in
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed == exact || trimmed.hasPrefix(prefix)
                }) {
                    managerFound = true
                    break
                }
            }
        }
        hasShizukuManagerInstalled = managerFound
        isCheckingInstall = false
    }

    /// Finishes setup with the app already on the phone. Only offered when the
    /// package was detected, and never during an explicit reinstall.
    func continueWithInstalledApp() {
        guard isInstalled, !activity.isWorking, !isCheckingInstall else { return }
        guard let device = attachedDevice else {
            activity = .failure("No phone is attached over ADB.")
            return
        }
        skippingInstall = true
        activity = .working("Granting phone permissions…")
        Task { @MainActor in
            // The package is there; grant its runtime permissions and start the
            // service before pairing, exactly like a fresh install does.
            await grantPermissions(device)
            activity = .working("Starting the phone app…")
            _ = try? await adb.shell(
                ["am", "start-foreground-service", "-n", SetupConfig.serviceComponent],
                serial: device.serial
            )
            activity = .success("Using the phone app that is already installed.")
            step = .preferences
        }
    }

    @MainActor
    func grantPermissions(_ device: AdbDevice) async {
        permissionFailures = await adb.grantAppAccess(serial: device.serial)
    }

    func resetFlow() {
        step = .welcome
        intent = .addPhone
        connectMethod = .usb
        wirelessPairAddress = ""
        wirelessPairCode = ""
        wirelessConnectAddress = ""
        selectedSerial = nil
        showAddNewConnection = false
        activity = .idle
        needsReplace = false
        isInstalled = false
        isCheckingInstall = false
        hasShizukuManagerInstalled = nil
        skippingInstall = false
        permissionFailures = []
        pairResult = .idle
        shizukuActivity = .idle
        preferenceResults = [:]
        isApplying = false
        allowsRegisteredDevice = false
        lastSetup = nil
        apkPath = Self.resolveAPKPath()
        syncBundledSignerState()
    }

    // MARK: Device discovery

    /// Polls `adb devices` while the connect page is open. Stops on page change
    /// or dismiss so the popover never polls in the background.
    func beginScan() {
        scanTask?.cancel()
        guard adb.hasExecutable else {
            isScanning = false
            return
        }
        isScanning = true
        scanTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPresented, self.step == .connect else { break }
                await self.refreshDevices()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            // A newer scan may already be running; only the cancelled task's
            // own tail is allowed to report idle.
            if !Task.isCancelled {
                self?.isScanning = false
            }
        }
    }

    /// Reads `adb devices` and resolves each ready phone's hardware ID once per
    /// active ADB serial so IP/port changes stay matched to the same phone.
}
