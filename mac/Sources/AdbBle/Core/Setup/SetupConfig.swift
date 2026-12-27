import Foundation

/// Fixed facts about the phone app the setup flow installs.
enum SetupConfig {
    /// SHA-256 of the Android release signing certificate. Regenerate the key
    /// with `make android-cert`, rebuild with `make android`, then update this.
    static let releaseSignerSHA256 = "c5b3aa98be35599082ced340479c33920ef458ee811b3780d89f1f7beac5d835"

    static let package = "in.sj010.adbble"
    /// Manager APKs recognized by setup and generated Android runtime checks.
    /// Sui is module-based; detect it through the live Shizuku API instead.
    static let shizukuManagerPackages = ["moe.shizuku.privileged.api"]

    /// versionCode of the APK bundled in this build. `scripts/mac-build.sh`
    /// refuses to bundle an APK whose versionCode differs, so the Mac can never
    /// offer an update to a build it does not actually ship.
    static let bundledAppVersionCode = 101
    static let bundledAppVersionName = "0.1.1"
    /// Build fingerprint stamped into Info.plist by `scripts/mac-build.sh`.
    static var bundledAppBuild: String? {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "AdbBleBundledApkBuild") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw?.isEmpty == false ? raw : nil
    }
    static let serviceComponent = "in.sj010.adbble/.service.AdbBleService"
    static let notifListener = "in.sj010.adbble/.notify.NotificationForwarder"
    static let tileComponent = "in.sj010.adbble/.service.AdbTileService"
    static let systemUI = "com.android.systemui"

    /// Runtime permissions granted over ADB right after install. Android 14
    /// refuses the connectedDevice foreground service without the Bluetooth
    /// trio, which is what stopped the phone app from connecting.
    static let runtimePermissions = [
        "android.permission.BLUETOOTH_CONNECT",
        "android.permission.BLUETOOTH_SCAN",
        "android.permission.BLUETOOTH_ADVERTISE",
        "android.permission.ACCESS_FINE_LOCATION",
        "android.permission.ACCESS_COARSE_LOCATION",
        "android.permission.POST_NOTIFICATIONS",
        "android.permission.READ_MEDIA_IMAGES",
        "android.permission.READ_CONTACTS",
        "android.permission.READ_CALL_LOG",
        "android.permission.READ_PHONE_STATE",
        "android.permission.ANSWER_PHONE_CALLS",
        // Shizuku's custom permission can be granted by shell; without it the
        // phone cannot open its wireless ADB port after a reinstall.
        "moe.shizuku.manager.permission.API_V23",
    ]

    // MARK: - Persistence keys

    static let devicesKey = "setupDevices"
    static let pairTokenKey = "phonePairToken"
    /// Set when the user closes the wizard without setting up a phone.
    static let onboardingDismissedKey = "setupOnboardingDismissed"

    /// Hex token length in characters. Eight bytes keeps the CB04 pair write
    /// inside the default ATT MTU.
    static let pairTokenLength = 16

    /// APK sealed inside `Contents/Resources`. `scripts/mac-build.sh` already
    /// verified its release signer at build time, so runtime does not need a JDK.
    static var bundledAPKPath: String? {
        Bundle.main.resourceURL?.appendingPathComponent("adb-ble.apk").standardizedFileURL.path
    }

    static func isBundledAPK(path: String) -> Bool {
        guard let bundled = bundledAPKPath else { return false }
        return URL(fileURLWithPath: path).standardizedFileURL.path == bundled
    }
}

/// Per-install token that ties the phone app to this Mac. Stored in
/// UserDefaults on purpose: an ad-hoc signed build gets a new keychain ACL on
/// every rebuild, which would prompt for access each time.
enum PairToken {
    static var value: String {
        let defaults = UserDefaults.standard
        if let stored = defaults.string(forKey: SetupConfig.pairTokenKey),
           stored.count == SetupConfig.pairTokenLength,
           stored.allSatisfy({ $0.isHexDigit }) {
            return stored
        }
        var bytes = [UInt8](repeating: 0, count: SetupConfig.pairTokenLength / 2)
        var generator = SystemRandomNumberGenerator()
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: .min ... .max, using: &generator)
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        defaults.set(token, forKey: SetupConfig.pairTokenKey)
        return token
    }

    /// Raw bytes for the CB04 pair write.
    static var bytes: Data {
        let token = value
        var data = Data(capacity: token.count / 2)
        var index = token.startIndex
        while index < token.endIndex {
            let next = token.index(index, offsetBy: 2)
            guard let byte = UInt8(token[index..<next], radix: 16) else { return Data() }
            data.append(byte)
            index = next
        }
        return data
    }
}
