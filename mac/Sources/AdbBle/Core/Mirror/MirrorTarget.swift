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
    /// Launcher/SystemUI and invalid packages are skipped. Screen off still
    /// resolves: Android keeps the last foreground app, shown as last opened.
    static func resolve(
        foreground: String?,
        previous: String?
    ) -> String? {
        for candidate in [foreground, previous] {
            guard let package = candidate,
                  isValidPackageName(package),
                  !BatteryStatusText.isLauncherOrSystem(package: package) else { continue }
            return package
        }
        return nil
    }

    /// Parses the resumed activity package from `dumpsys activity activities`,
    /// returning nil for launchers, SystemUI, or invalid packages.
    static func foregroundPackage(fromDumpsys output: String) -> String? {
        for line in output.components(separatedBy: .newlines) {
            guard line.contains("ResumedActivity"),
                  let range = line.range(of: "ActivityRecord{") else { continue }
            let fields = line[range.upperBound...].split(separator: " ")
            guard let component = fields.first(where: { $0.contains("/") }),
                  let pkg = component.split(separator: "/", maxSplits: 1).first else { continue }
            return resolve(foreground: String(pkg), previous: nil)
        }
        return nil
    }
}
