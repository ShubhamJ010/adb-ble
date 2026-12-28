import Foundation

/// One battery reading for the Mac-side trend estimate. Samples come only
/// from CB07 telemetry the Mac already receives. No phone work.
struct BatterySample: Equatable, Sendable {
    let date: Date
    let pct: Int
}

/// Short-window battery trend: charging ETA and drain rate from recent
/// `CB07` readings. Pure and clock-injected so tests drive it with fixed
/// dates.
struct BatteryTrendTracker: Equatable, Sendable {
    private(set) var samples: [BatterySample] = []
    private(set) var isCharging = false

    static let window: TimeInterval = 15 * 60
    static let minimumSpan: TimeInterval = 3 * 60
    static let minimumDeltaPct = 2
    static let resetJumpPct = 5

    mutating func record(pct: Int?, isCharging: Bool, at date: Date) {
        guard let pct else {
            reset()
            return
        }
        if samples.isEmpty || self.isCharging != isCharging {
            samples = []
        } else if let last = samples.last, abs(pct - last.pct) > Self.resetJumpPct {
            samples = []
        }
        self.isCharging = isCharging
        samples.append(BatterySample(date: date, pct: pct))
        let cutoff = date.addingTimeInterval(-Self.window)
        samples.removeAll { $0.date < cutoff }
    }

    mutating func reset() {
        samples = []
        isCharging = false
    }

    /// Signed percent per hour over the gated window, or nil while the
    /// samples span too little time or too little change to trust.
    var ratePctPerHour: Double? {
        guard let first = samples.first, let last = samples.last else { return nil }
        let span = last.date.timeIntervalSince(first.date)
        let delta = last.pct - first.pct
        guard span >= Self.minimumSpan, abs(delta) >= Self.minimumDeltaPct else { return nil }
        return Double(delta) / span * 3600
    }

    /// Minutes to full at the current charging rate. Nil when not charging
    /// or when the rate is not trusted yet.
    func minutesToFull(pct: Int) -> Int? {
        guard isCharging, let rate = ratePctPerHour, rate > 0 else { return nil }
        return Int(((Double(100 - pct) / rate) * 60).rounded())
    }

    /// Positive percent per hour drained on battery. Nil while untrusted
    /// or while charging.
    var drainPctPerHour: Double? {
        guard !isCharging, let rate = ratePctPerHour, rate < 0 else { return nil }
        return -rate
    }
}

enum BatteryStatusText {
    static func chargeText(pct: Int?, minutesToFull: Int?) -> String {
        if pct == 100 { return "Full" }
        guard let minutes = minutesToFull else { return "Charging" }
        if minutes > 12 * 60 { return "Slow charge" }
        if minutes >= 60 {
            let hours = minutes / 60
            let rest = minutes % 60
            return rest == 0 ? "~\u{00A0}\(hours)h to full" : "~\u{00A0}\(hours)h \(rest)m to full"
        }
        return "~\u{00A0}\(max(minutes, 1))m to full"
    }

    static func drainText(pctPerHour: Double?) -> String? {
        guard let pctPerHour else { return nil }
        let rounded = Int(pctPerHour.rounded())
        guard rounded >= 1 else { return nil }
        return "-\(rounded)%/hr"
    }

    /// Readable short name for a foreground package. Known apps map to
    /// their display name. Other packages use the last segment.
    static func shortAppName(forPackage package: String) -> String {
        let known: [(needle: String, name: String)] = [
            ("whatsapp", "WhatsApp"),
            ("telegram", "Telegram"),
            ("instagram", "Instagram"),
            ("messenger", "Messenger"),
            ("youtube", "YouTube"),
            ("spotify", "Spotify"),
            ("gmail", "Gmail"),
            ("chrome", "Chrome"),
            ("settings", "Settings"),
            ("dialer", "Phone"),
            (".phone", "Phone"),
            ("calendar", "Calendar"),
            ("clock", "Clock"),
            ("camera", "Camera"),
            ("maps", "Maps"),
            ("photos", "Photos"),
            (".drive", "Drive"),
            ("files", "Files"),
        ]
        let lowered = package.lowercased()
        for entry in known where lowered.contains(entry.needle) {
            return entry.name
        }
        let last = package.split(separator: ".").last.map(String.init) ?? package
        guard let first = last.first else { return last }
        return first.uppercased() + last.dropFirst()
    }

    static func isLauncherOrSystem(package: String) -> Bool {
        let lowered = package.lowercased()
        return lowered == "com.android.systemui"
            || lowered.contains("launcher")
            || lowered.hasSuffix(".home")
    }
}

/// One line of live phone state for the Device card, resolved from state
/// the Mac already holds. `chargeText` is nil on battery. `stateText` is
/// nil until a screen state arrives this link, so unknown never reads
/// as "Screen off".
struct PhoneStatusLine: Equatable, Sendable {
    let chargeText: String?
    let chargeSymbol: String?
    let stateText: String?
    let stateSymbol: String?

    var text: String {
        let joined = [chargeText, stateText].compactMap { $0 }.joined(separator: " \u{00B7} ")
        return joined.isEmpty ? "On battery" : joined
    }

    /// Single leading glyph: bolt while charging, else the state symbol,
    /// else the caller's battery-percent glyph.
    func leaderSymbol(fallback: String) -> String {
        chargeSymbol ?? stateSymbol ?? fallback
    }

    struct ResolveInput {
        var isCharging: Bool
        var chargeText: String?
        var screenStateKnown: Bool
        var isScreenOn: Bool
        var lockStateKnown: Bool
        var isLocked: Bool
        var foregroundApp: String?
        var appDisplayName: String?
    }

    static func resolve(_ input: ResolveInput) -> PhoneStatusLine {
        let charge = input.isCharging ? (input.chargeText ?? "Charging") : nil
        let chargeSym = input.isCharging ? "bolt.fill" : nil

        guard input.screenStateKnown else {
            // Battery glyph keys off the percent instead of a state symbol.
            return PhoneStatusLine(
                chargeText: charge,
                chargeSymbol: chargeSym,
                stateText: nil,
                stateSymbol: nil
            )
        }
        if !input.isScreenOn {
            return PhoneStatusLine(
                chargeText: charge, chargeSymbol: chargeSym,
                stateText: "Screen off", stateSymbol: "moon.zzz.fill"
            )
        }
        if input.lockStateKnown, input.isLocked {
            return PhoneStatusLine(
                chargeText: charge, chargeSymbol: chargeSym,
                stateText: "Locked", stateSymbol: "lock.fill"
            )
        }
        if let foregroundApp = input.foregroundApp, !BatteryStatusText.isLauncherOrSystem(package: foregroundApp) {
            let name = input.appDisplayName
                ?? BatteryStatusText.shortAppName(forPackage: foregroundApp)
            if !name.isEmpty {
                return PhoneStatusLine(
                    chargeText: charge, chargeSymbol: chargeSym,
                    stateText: name, stateSymbol: "iphone"
                )
            }
        }
        return PhoneStatusLine(
            chargeText: charge, chargeSymbol: chargeSym,
            stateText: "Awake", stateSymbol: "sun.max.fill"
        )
    }
}
