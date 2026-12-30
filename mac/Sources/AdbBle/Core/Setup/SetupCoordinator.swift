import Foundation
import Observation

// MARK: - Model

/// A phone this Mac has installed onto and paired with.
@Observable
final class SetupCoordinator {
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
    var isChecking = false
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
    var isCheckingInstall = false
    var skippingInstall = false
    /// Permissions `pm grant` refused, shown on the install page.
    var permissionFailures: [String] = []
    var preferences = PhonePreferences()
    var pairResult: Activity = .idle
    var preferenceResults: [PhoneOption: Activity] = [:]
    var isApplying = false
    var allowsRegisteredDevice = false
    var lastSetup: SetupDeviceRecord?
    var registry: [SetupDeviceRecord] = []
    /// Fired after the pair token reaches the phone, so the live BLE link can
    /// prove it without waiting for a reconnect.
    var onPairTokenWritten: (() -> Void)?
    /// Fired whenever setup invokes `adb`, so quit knows to clean up the daemon.
    var onAdbUsed: (() -> Void)?
    /// Fired when the floating setup window should appear.
    @ObservationIgnored var onPresent: (() -> Void)?
    /// Fired when the floating setup window should close.
    @ObservationIgnored var onDismiss: (() -> Void)?

    let adb: AdbRunning
    let defaults: UserDefaults
    var scanTask: Task<Void, Never>?
    var hardwareIds: [String: String] = [:]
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

    #if DEBUG
    /// Snapshot-only fixture: fills the paired list without touching defaults.
    func seedSnapshotDevices(_ records: [SetupDeviceRecord]) {
        registry = records
    }
    #endif

}
