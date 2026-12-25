import Foundation
import Observation

// MARK: - Model

/// A phone this Mac has installed onto and paired with.
struct SetupDeviceRecord: Codable, Identifiable, Equatable, Hashable {
    /// Stable identifier for the phone: hardware serial (`ro.serialno` /
    /// `android_id`) so port, IP, and USB/Wi-Fi changes keep one entry.
    /// Legacy records fall back to the host part of `serial` until upgraded.
    let identity: String
    /// Last ADB address. The port changes, so Settings does not show it.
    var serial: String
    var name: String
    var model: String
    var pairedAt: Date

    var id: String { identity }

    /// Matches an attached device by hardware ID, or by host for legacy records
    /// that were saved before hardware IDs were stored.
    func matches(_ device: AdbDevice) -> Bool {
        if identity == device.identity { return true }
        let isLegacyHostKey = identity == AdbDevice.identity(forSerial: serial)
        return isLegacyHostKey && identity == AdbDevice.identity(forSerial: device.serial)
    }

    private enum CodingKeys: String, CodingKey {
        case identity, serial, name, model, pairedAt
    }

    init(identity: String, serial: String, name: String, model: String, pairedAt: Date) {
        self.identity = identity
        self.serial = serial
        self.name = name
        self.model = model
        self.pairedAt = pairedAt
    }

    /// Records saved before `identity` existed stored only the serial. Deriving
    /// the key here lets the load merge collapse duplicate ports into one phone.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let serial = try container.decode(String.self, forKey: .serial)
        self.serial = serial
        self.name = try container.decode(String.self, forKey: .name)
        self.model = try container.decode(String.self, forKey: .model)
        self.pairedAt = try container.decode(Date.self, forKey: .pairedAt)
        self.identity = try container.decodeIfPresent(String.self, forKey: .identity)
            ?? AdbDevice.identity(forSerial: serial)
    }
}

/// The wizard pages. Order matters: the rail draws them in this order.
enum SetupStep: Int, CaseIterable, Identifiable {
    case welcome
    case connect
    case install
    case preferences
    case done

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .welcome: return "Set up a phone"
        case .connect: return "Connect over ADB"
        case .install: return "Android app"
        case .preferences: return "Phone settings"
        case .done: return "Ready"
        }
    }

    var symbol: String {
        switch self {
        case .welcome: return "sparkles"
        case .connect: return "cable.connector"
        case .install: return "shippingbox.fill"
        case .preferences: return "slider.horizontal.3"
        case .done: return "checkmark.seal.fill"
        }
    }
}

/// What the wizard is doing. Every intent uses the same pages and styling;
/// only the install step and the final wording change.
enum SetupIntent: Equatable {
    case addPhone
    case update
    case reinstall

    var installTitle: String {
        switch self {
        case .addPhone: return "Install ADB BLE"
        case .update: return "Update ADB BLE"
        case .reinstall: return "Reinstall ADB BLE"
        }
    }

    var installAction: String {
        switch self {
        case .addPhone: return "Install over ADB"
        case .update: return "Update Android app"
        case .reinstall: return "Reinstall Android app"
        }
    }

    var installSymbol: String {
        switch self {
        case .addPhone: return "shippingbox.fill"
        case .update: return "arrow.triangle.2.circlepath.circle.fill"
        case .reinstall: return "arrow.clockwise.circle.fill"
        }
    }

    var doneTitle: String {
        switch self {
        case .addPhone: return "Ready"
        case .update: return "Updated"
        case .reinstall: return "Set up again"
        }
    }

    /// Only already-paired phones can wake wireless ADB over Bluetooth during Connect.
    var usesBluetoothInConnect: Bool {
        self != .addPhone
    }

    var cliValue: String {
        switch self {
        case .addPhone: return "add"
        case .update: return "update"
        case .reinstall: return "reinstall"
        }
    }

    init?(cliValue: String) {
        switch cliValue {
        case "add": self = .addPhone
        case "update": self = .update
        case "reinstall": self = .reinstall
        default: return nil
        }
    }
}

enum SetupConnectMethod: String, CaseIterable, Identifiable {
    case usb = "USB"
    case wireless = "Wireless"

    var id: String { rawValue }
}

/// One optional phone setting the wizard writes over ADB.
enum PhoneOption: String, CaseIterable, Identifiable {
    case suppressCopiedPopup
    case notificationAccess
    case batteryWhitelist
    case pinQuickTile

    var id: String { rawValue }

    var title: String {
        switch self {
        case .suppressCopiedPopup: return "Silence the copied popup"
        case .notificationAccess: return "Forward notifications"
        case .batteryWhitelist: return "Survive battery saver"
        case .pinQuickTile: return "Pin the Quick Settings tile"
        }
    }

    var detail: String {
        switch self {
        case .suppressCopiedPopup:
            return "Blocks the system copied toast. This also hides other System UI toasts."
        case .notificationAccess:
            return "Lets Android send app notifications to this Mac."
        case .batteryWhitelist:
            return "Keeps the Bluetooth link alive when the battery is low."
        case .pinQuickTile:
            return "Adds the Mac tile to the phone's Quick Settings. Move or remove it there whenever you like."
        }
    }

}

// MARK: - Coordinator

/// Owns the floating setup wizard: device discovery over ADB, the pinned APK
/// install, the phone settings, and the registered phone list.
@Observable
final class SetupCoordinator {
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

    var step: SetupStep = .welcome
    var intent: SetupIntent = .addPhone
    var connectMethod: SetupConnectMethod = .usb
    var wirelessPairAddress = ""
    var wirelessPairCode = ""
    var wirelessConnectAddress = ""
    var selectedSerial: String?
    var showAddNewConnection = false
    var isPresented = false
    var devices: [AdbDevice] = []
    var isScanning = false
    private(set) var isChecking = false
    var activity: Activity = .idle
    /// Result of the optional Done-step Shizuku install/start button.
    var shizukuActivity: Activity = .idle
    var apkPath: String?
    var signerMatches: Bool?
    var signerDigest: String?
    var needsReplace = false
    /// Whether the phone already has the app package installed. Detected over
    /// ADB on entering the install page so setup can finish without reinstalling.
    var isInstalled = false
    /// Whether a supported Shizuku manager APK is present on the selected phone.
    var hasShizukuManagerInstalled: Bool?
    private(set) var isCheckingInstall = false
    var skippingInstall = false
    /// Permissions `pm grant` refused, shown on the install page.
    var permissionFailures: [String] = []
    var preferences = PhonePreferences()
    var pairResult: Activity = .idle
    var preferenceResults: [PhoneOption: Activity] = [:]
    var isApplying = false
    var allowsRegisteredDevice = false
    var lastSetup: SetupDeviceRecord?
    private(set) var registry: [SetupDeviceRecord] = []
    /// Fired after the pair token reaches the phone, so the live BLE link can
    /// prove it without waiting for a reconnect.
    var onPairTokenWritten: (() -> Void)?
    /// Fired whenever setup invokes `adb`, so quit knows to clean up the daemon.
    var onAdbUsed: (() -> Void)?
    /// Fired when the floating setup window should appear.
    @ObservationIgnored var onPresent: (() -> Void)?
    /// Fired when the floating setup window should close.
    @ObservationIgnored var onDismiss: (() -> Void)?

    var isAdbAvailable: Bool { adb.hasExecutable }

    private let adb: AdbRunning
    private let defaults: UserDefaults
    private var scanTask: Task<Void, Never>?
    private var hardwareIds: [String: String] = [:]
    /// APK signature check seam for headless setup; tests replace it.
    @ObservationIgnored var apkVerifier: (URL) async throws -> Bool = { url in
        try await ApkSigner.certificateDigest(apkURL: url) == SetupConfig.releaseSignerSHA256
    }
    /// Shizuku fork APK download seam for `runShizukuSetup`; tests replace it.
    @ObservationIgnored var shizukuDownloader: () async throws -> ShizukuInstaller.Download = {
        try await ShizukuInstaller.downloadLatestAPK()
    }

    init(adb: AdbRunning = AdbRunner(), defaults: UserDefaults = .standard) {
        self.adb = adb
        self.defaults = defaults
        self.apkPath = Self.resolveAPKPath()
        syncBundledSignerState()
        if let data = defaults.data(forKey: SetupConfig.devicesKey),
           let decoded = try? JSONDecoder().decode([SetupDeviceRecord].self, from: data) {
            self.registry = Self.merged(decoded)
            if registry.count != decoded.count {
                saveRegistry()
            }
        }
    }

    // MARK: Derived state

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
        guard !CommandLine.arguments.contains("--snapshot") else { return }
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

    private func present(_ intent: SetupIntent, allowsRegistered: Bool) {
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

    func resumeScanIfNeeded() {
        guard isPresented, step == .connect, scanTask == nil else { return }
        beginScan()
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
    private func grantPermissions(_ device: AdbDevice) async {
        permissionFailures = await adb.grantAppAccess(serial: device.serial)
    }

    private func resetFlow() {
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

    private func syncBundledSignerState() {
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
    private func isTilePinned(serial: String) async -> Bool {
        guard let output = try? await adb.shell(
            ["settings", "get", "secure", "sysui_qs_tiles"],
            serial: serial
        ) else { return false }
        return output.contains(SetupConfig.tileComponent)
    }

    private var pairTokenCommand: [String] {
        [
            "am", "start-foreground-service",
            "-n", SetupConfig.serviceComponent,
            "--es", "pair_token", PairToken.value,
        ]
    }

    private func command(for option: PhoneOption, enabled: Bool) -> [String] {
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

    /// Snapshot-only fixture: fills the paired list without touching defaults.
    func seedSnapshotDevices(_ records: [SetupDeviceRecord]) {
        registry = records
    }

    private func register(_ device: AdbDevice) {
        let record = SetupDeviceRecord(
            identity: device.identity,
            serial: device.serial,
            name: device.displayName,
            model: device.model ?? "",
            pairedAt: Date()
        )
        registry.removeAll { $0.matches(device) }
        registry.insert(record, at: 0)
        lastSetup = record
        saveRegistry()
    }

    /// Upgrades legacy host-keyed records to the phone's hardware ID once seen
    /// over ADB and refreshes the displayed serial if the phone moved IP/port.
    private func migrateRegistryRecords(for devices: [AdbDevice]) {
        var changed = false
        var updated = registry
        for device in devices where device.isReady {
            for index in updated.indices where updated[index].matches(device) {
                let current = updated[index]
                let newIdentity = device.identity
                if current.identity != newIdentity || current.serial != device.serial {
                    updated[index] = SetupDeviceRecord(
                        identity: newIdentity,
                        serial: device.serial,
                        name: current.name,
                        model: current.model,
                        pairedAt: current.pairedAt
                    )
                    changed = true
                }
            }
        }
        guard changed else { return }
        registry = Self.merged(updated)
        saveRegistry()
    }

    /// One record per identity, newest wins. Collapses the same phone saved
    /// more than once before the key ignored the wireless port.
    private static func merged(_ records: [SetupDeviceRecord]) -> [SetupDeviceRecord] {
        var newest: [String: SetupDeviceRecord] = [:]
        for record in records {
            if let kept = newest[record.identity], kept.pairedAt >= record.pairedAt {
                continue
            }
            newest[record.identity] = record
        }
        return newest.values.sorted { $0.pairedAt > $1.pairedAt }
    }

    private func saveRegistry() {
        guard let data = try? JSONEncoder().encode(registry) else { return }
        defaults.set(data, forKey: SetupConfig.devicesKey)
    }
}

// MARK: - Headless setup (CLI `adbble --setup`)

/// Result of a headless setup run, shaped for the control socket JSON.
struct SetupCLIResult: Codable, Equatable {
    struct Device: Codable, Equatable {
        let serial: String
        let name: String
        let model: String
        let identity: String
        let registered: Bool
    }

    let completed: Bool
    let step: String
    let intent: String
    let device: Device?
    let installed: Bool
    let versionCode: Int
    let versionName: String
    let permissionsFailed: [String]
    let preferences: [String: String]
    let warnings: [String]
    let message: String
    let next: [String]
    let shizuku: ShizukuSetupResult?
}

struct SetupCLIOutcome: Equatable {
    let ok: Bool
    let code: String?
    let message: String
    let next: [String]
    let result: SetupCLIResult?

    static func failure(code: String, message: String, next: [String] = []) -> SetupCLIOutcome {
        SetupCLIOutcome(ok: false, code: code, message: message, next: next, result: nil)
    }
}

extension SetupCoordinator {
    /// Headless version of the Setup wizard for agents. Never touches UI state.
    /// Returns structured guidance (`next`) when the user must act on the phone.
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

        if pairAddress != nil || pairCode != nil {
            guard let pairAddress, let pairCode, !pairAddress.isEmpty, !pairCode.isEmpty else {
                return .failure(
                    code: "invalid_params",
                    message: "Provide both --pair <ip:port> and --code <6-digit code>",
                    next: [
                        "adbble --setup --pair <ip:port> --code <code> [--connect <ip:port>]",
                        "adbble --setup --connect <ip:port>"
                    ]
                )
            }
            guard let endpoint = Endpoint(address: pairAddress), endpoint.isUsable else {
                return .failure(
                    code: "invalid_params",
                    message: "Pairing address must be <ip>:<port> from the phone's Wireless debugging screen.",
                    next: [
                        "Open Wireless debugging on the phone and copy the pairing IP:port and 6-digit code.",
                        "adbble --setup --pair <ip:port> --code <code>"
                    ]
                )
            }
            do {
                _ = try await adb.pair(endpoint: endpoint, code: pairCode)
            } catch {
                return .failure(
                    code: "pair_failed",
                    message: "Pairing failed: \(error.localizedDescription)",
                    next: ["Check the pairing IP:port and 6-digit code on the phone's Wireless debugging screen, then retry."]
                )
            }
        }

        if let connectAddress {
            guard let endpoint = Endpoint(address: connectAddress), endpoint.isUsable else {
                return .failure(
                    code: "invalid_params",
                    message: "Connect address must be <ip>:<port> from the phone's Wireless debugging screen.",
                    next: ["adbble --setup --connect <ip:port>"]
                )
            }
            do {
                _ = try await adb.connect(to: endpoint)
            } catch {
                return .failure(
                    code: "connect_failed",
                    message: "Connect failed: \(error.localizedDescription)",
                    next: ["Check the Wireless debugging IP:port and that phone and Mac share Wi-Fi, then retry adbble --setup --connect <ip:port>."]
                )
            }
        }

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
        let target: AdbDevice
        if let requestedSerial, !requestedSerial.isEmpty {
            guard let found = listed.first(where: { $0.serial == requestedSerial }) else {
                return .failure(
                    code: "device_not_found",
                    message: "No ADB device with serial '\(requestedSerial)'.",
                    next: [
                        "Run 'adb devices -l' to see attached serials.",
                        "Connect the phone (USB or 'adbble --setup --connect <ip:port>'), then retry."
                    ]
                )
            }
            guard found.isReady else { return deviceNotReady(found) }
            target = found
        } else {
            let candidates: [AdbDevice]
            switch intent {
            case .addPhone:
                candidates = ready.filter { !isRegistered($0) }
            case .update, .reinstall:
                candidates = ready
            }
            if candidates.isEmpty {
                if intent == .addPhone, !ready.isEmpty {
                    let names = ready.map { "\($0.displayName) (\($0.serial))" }.joined(separator: ", ")
                    return .failure(
                        code: "already_setup",
                        message: "This phone is already set up: \(names).",
                        next: [
                            "To update the app and keep its data: adbble --setup --intent update",
                            "To reinstall fresh: adbble --setup --intent reinstall --yes",
                            "To only install or start Shizuku: adbble shizuku --serial <serial>",
                            "To add a different phone: connect it over USB or use --connect <ip:port>."
                        ]
                    )
                }
                if let blocked = listed.first(where: { $0.needsApproval || $0.isOffline }) {
                    return deviceNotReady(blocked)
                }
                return .failure(
                    code: "no_device",
                    message: "No Android phone is attached over ADB.",
                    next: [
                        "USB: connect the phone with a USB cable, turn on USB debugging in Developer options, and approve the prompt on the phone.",
                        "Wireless first time: turn on Wireless debugging on the phone, then run adbble --setup --pair <pair-ip:port> --code <code> --connect <connect-ip:port>.",
                        "Wireless already paired: run adbble --setup --connect <ip:port>.",
                        "Then rerun adbble --setup."
                    ]
                )
            }
            if candidates.count > 1 {
                let list = candidates.map { "\($0.serial) (\($0.displayName))" }.joined(separator: ", ")
                return .failure(
                    code: "multiple_devices",
                    message: "Multiple phones attached: \(list).",
                    next: ["Pass --serial <serial> to choose the target phone, then rerun adbble --setup."]
                )
            }
            target = candidates[0]
        }

        if intent == .addPhone, isRegistered(target) {
            return .failure(
                code: "already_setup",
                message: "\(target.displayName) (\(target.serial)) is already set up.",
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
                code: "apk_missing",
                message: "The bundled Android app is missing.",
                next: ["Run 'make android', then 'make install' on the Mac build, then retry adbble --setup."]
            )
        }
        if !SetupConfig.isBundledAPK(path: path) {
            let trusted: Bool
            do {
                trusted = try await apkVerifier(URL(fileURLWithPath: path))
            } catch {
                return .failure(
                    code: "bad_signature",
                    message: "The APK signature could not be verified: \(error.localizedDescription)",
                    next: ["Rebuild the bundled APK with the pinned release key: make android, then make install."]
                )
            }
            guard trusted else {
                return .failure(
                    code: "bad_signature",
                    message: "This APK is signed by a different key.",
                    next: ["Rebuild the bundled APK with the pinned release key: make android, then make install."]
                )
            }
        }

        var warnings: [String] = []
        if intent == .reinstall {
            do {
                _ = try await adb.uninstallApp(SetupConfig.package, serial: target.serial)
            } catch {
                // Match the wizard: uninstall is best effort before a fresh install.
                warnings.append("Uninstall reported: \(error.localizedDescription)")
            }
        }
        do {
            _ = try await adb.installApp(atPath: path, serial: target.serial)
        } catch {
            let message = error.localizedDescription
            if message.localizedCaseInsensitiveContains("UPDATE_INCOMPATIBLE") {
                return .failure(
                    code: "signature_mismatch",
                    message: "A copy signed with another key is already installed on \(target.displayName).",
                    next: ["Run 'adbble --setup --intent reinstall --yes' to replace it (erases the phone app's settings)."]
                )
            }
            return .failure(
                code: "install_failed",
                message: "Install failed: \(message)",
                next: ["Check the phone connection and debugging approval, then retry adbble --setup."]
            )
        }

        let permissionsFailed = await adb.grantAppAccess(serial: target.serial)

        do {
            _ = try await adb.shell(pairTokenCommand, serial: target.serial)
            onPairTokenWritten?()
        } catch {
            return .failure(
                code: "pair_token_failed",
                message: "The Mac pair token could not be written: \(error.localizedDescription)",
                next: ["Check the phone connection, then retry adbble --setup."]
            )
        }

        var preferenceResults: [String: String] = [:]
        for option in PhoneOption.allCases {
            guard preferences.isEnabled(option) else {
                preferenceResults[option.rawValue] = "skipped"
                continue
            }
            if option == .pinQuickTile, await isTilePinned(serial: target.serial) {
                preferenceResults[option.rawValue] = "already_pinned"
                continue
            }
            do {
                _ = try await adb.shell(command(for: option, enabled: true), serial: target.serial)
                preferenceResults[option.rawValue] = "applied"
            } catch {
                preferenceResults[option.rawValue] = "failed"
                if option != .pinQuickTile {
                    warnings.append("\(option.title) failed: \(error.localizedDescription)")
                }
            }
        }

        var registeredDevice = target
        if registeredDevice.hardwareId == nil,
           let resolved = await adb.hardwareIdentifier(serial: target.serial) {
            hardwareIds[target.serial] = resolved
            registeredDevice.hardwareId = resolved
        }
        register(registeredDevice)

        var next: [String]
        switch intent {
        case .addPhone: next = ["adbble status", "adbble adb connect"]
        case .update: next = ["adbble status"]
        case .reinstall: next = ["adbble status"]
        }
        var shizukuResult: ShizukuSetupResult?
        if withShizuku {
            let shizuku = await runShizukuSetup(serial: target.serial)
            if let result = shizuku.result {
                shizukuResult = result
                next.insert(contentsOf: result.next, at: 0)
            } else {
                warnings.append("Shizuku: \(shizuku.message)")
                next.insert(contentsOf: shizuku.next, at: 0)
            }
        } else if !(await adb.isPackageInstalled(ShizukuInstaller.package, serial: target.serial)) {
            next.insert("For wireless ADB wake, install Shizuku (recommended thedjchi fork): adbble shizuku --serial \(target.serial)", at: 0)
        }
        let message = "\(target.displayName) is ready. Android app \(SetupConfig.bundledAppVersionName) is installed and linked."
        let result = SetupCLIResult(
            completed: true,
            step: "done",
            intent: intent.cliValue,
            device: SetupCLIResult.Device(
                serial: registeredDevice.serial,
                name: registeredDevice.displayName,
                model: registeredDevice.model ?? "",
                identity: registeredDevice.identity,
                registered: true
            ),
            installed: true,
            versionCode: SetupConfig.bundledAppVersionCode,
            versionName: SetupConfig.bundledAppVersionName,
            permissionsFailed: permissionsFailed,
            preferences: preferenceResults,
            warnings: warnings,
            message: message,
            next: next,
            shizuku: shizukuResult
        )
        return SetupCLIOutcome(ok: true, code: nil, message: message, next: next, result: result)
    }

    private func deviceNotReady(_ device: AdbDevice) -> SetupCLIOutcome {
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
        if let requestedSerial, !requestedSerial.isEmpty {
            guard let found = listed.first(where: { $0.serial == requestedSerial }) else {
                return .failure(
                    code: "device_not_found",
                    message: "No ADB device with serial '\(requestedSerial)'.",
                    next: [
                        "Run 'adb devices -l' to see attached serials.",
                        "Connect the phone, then retry adbble shizuku --serial <serial>."
                    ]
                )
            }
            guard found.isReady else {
                let blocked = deviceNotReady(found)
                return .failure(code: blocked.code ?? "device_offline", message: blocked.message, next: blocked.next)
            }
            target = found
        } else if ready.count == 1 {
            target = ready[0]
        } else if ready.count > 1 {
            let list = ready.map { "\($0.serial) (\($0.displayName))" }.joined(separator: ", ")
            return .failure(
                code: "multiple_devices",
                message: "Multiple phones attached: \(list).",
                next: ["Pass --serial <serial> to choose the target phone, then rerun adbble shizuku."]
            )
        } else if let blocked = listed.first(where: { $0.needsApproval || $0.isOffline }) {
            let outcome = deviceNotReady(blocked)
            return .failure(code: outcome.code ?? "device_offline", message: outcome.message, next: outcome.next)
        } else {
            return .failure(
                code: "no_device",
                message: "No Android phone is attached over ADB.",
                next: [
                    "Connect the phone over USB with debugging on, or run adbble --setup --connect <ip:port> first.",
                    "Approve the debugging prompt on the phone, then rerun adbble shizuku."
                ]
            )
        }

        let alreadyInstalled = await adb.isPackageInstalled(ShizukuInstaller.package, serial: target.serial)
        var version = "installed"
        if !alreadyInstalled {
            let download: ShizukuInstaller.Download
            do {
                download = try await shizukuDownloader()
            } catch {
                return .failure(
                    code: "shizuku_download_failed",
                    message: "Could not download the Shizuku fork: \(error.localizedDescription)",
                    next: [
                        "Check the internet connection, then retry adbble shizuku.",
                        "Or download the APK from \(ShizukuInstaller.forkPageURL.absoluteString), install it with 'adb -s \(target.serial) install <apk>', then rerun adbble shizuku."
                    ]
                )
            }
            version = download.version
            do {
                _ = try await adb.installApp(atPath: download.path, serial: target.serial)
            } catch {
                return .failure(
                    code: "shizuku_install_failed",
                    message: "Shizuku install failed: \(error.localizedDescription)",
                    next: [
                        "If another Shizuku build is installed, uninstall it on the phone: adb -s \(target.serial) uninstall \(ShizukuInstaller.package)",
                        "Then retry adbble shizuku."
                    ]
                )
            }
        }
        // Shell can grant Shizuku's custom permission; best effort.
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
}
