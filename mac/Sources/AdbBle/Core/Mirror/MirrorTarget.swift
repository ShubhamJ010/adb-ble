import Foundation

/// Which app the mirror should show in single-app mode. The package comes
/// from phone telemetry (CB07), so it is validated before it reaches any
/// shell command or control message.
enum MirrorTarget {
    /// Strict Android package name: dot-separated segments, each starting
    /// with a letter, no shell or whitespace characters.
    static func isValidPackageName(_ package: String) -> Bool {
        let parts = package.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, package.count <= 255 else { return false }
        for part in parts {
            guard let first = part.first, first.isASCII, first.isLetter else { return false }
            for scalar in part.unicodeScalars {
                let isAlpha = scalar.isASCII && scalar.properties.isAlphabetic
                let isDigit = scalar.isASCII && CharacterSet.decimalDigits.contains(scalar)
                guard isAlpha || isDigit || scalar == "_" else { return false }
            }
        }
        return true
    }

    /// Foreground app, else previous app, else nil (classic full mirror).
    /// Launcher/SystemUI and invalid packages are skipped; screen off means
    /// the reported package is stale, so it counts as unknown.
    static func resolve(
        foreground: String?,
        previous: String?,
        isScreenOn: Bool? = nil
    ) -> String? {
        if isScreenOn == false { return nil }
        for candidate in [foreground, previous] {
            guard let package = candidate,
                  isValidPackageName(package),
                  !BatteryStatusText.isLauncherOrSystem(package: package) else { continue }
            return package
        }
        return nil
    }
}
