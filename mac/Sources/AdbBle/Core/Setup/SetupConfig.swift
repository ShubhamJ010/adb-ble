import Foundation

/// Fixed facts about the phone app the setup flow installs.
enum SetupConfig {
    /// SHA-256 of the Android release signing certificate. Regenerate the key
    /// with `make android-cert`, rebuild with `make android`, then update this.
    static let releaseSignerSHA256 = "c5b3aa98be35599082ced340479c33920ef458ee811b3780d89f1f7beac5d835"

    static let package = "in.sj010.adbble"
    static let serviceComponent = "in.sj010.adbble/.service.AdbPortService"
    static let notifListener = "in.sj010.adbble/.notify.NotificationForwarder"
    static let tileComponent = "in.sj010.adbble/.service.AdbTileService"
    static let systemUI = "com.android.systemui"

    // MARK: - Persistence keys

    static let devicesKey = "setupDevices"
    static let pairTokenKey = "phonePairToken"
    /// Set when the user closes the wizard without setting up a phone.
    static let onboardingDismissedKey = "setupOnboardingDismissed"

    /// Hex token length in characters. Eight bytes keeps the CB04 pair write
    /// inside the default ATT MTU.
    static let pairTokenLength = 16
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
