import Foundation

/// Sound profile reported by Android `AudioManager.getRingerMode()`.
enum RingerMode: String, Sendable {
    case silent
    case vibrate
    case normal
}

/// One app in the phone's usage-ranked list (CB07 `used`), for the mirror
/// app picker. `foregroundMinutes` is total foreground time over 7 days.
struct PhoneUsedApp: Equatable, Sendable, Identifiable {
    let package: String
    let label: String
    let foregroundMinutes: Int

    var id: String { package }
}

/// Device telemetry delivered over BLE GATT `CB07` without ADB.
struct DeviceTelemetry: Equatable, Sendable {
    let batteryPct: Int?
    let isCharging: Bool
    let ringerMode: RingerMode?
    /// Android interruption filter (`NotificationManager` constants);
    /// nil on older payloads. != 1 (ALL) means DND is on.
    let dndFilter: Int?
    let notificationCount: Int
    let deviceName: String?
    /// Screen awake state, used by the clipboard screen gate. Nil on older payloads.
    let isScreenOn: Bool?
    /// Keyguard lock state (`KeyguardManager.isKeyguardLocked`). Nil on older payloads.
    let isLocked: Bool?
    /// Frontmost (most recently resumed) package, and the distinct one
    /// before it. Nil without Usage Access on the phone; when the screen
    /// is off these name the last-resumed app, not a visible one.
    let foregroundApp: String?
    let previousApp: String?
    /// Top 10 launchable apps by foreground usage over 7 days. Empty without
    /// Usage Access or on older phone payloads.
    let topUsedApps: [PhoneUsedApp]
    /// Installed phone app version, sent so the Mac can offer an update.
    let appVersionCode: Int?
    let appVersionName: String?
    /// 8-hex APK build tag (`bld`) so same-version rebuilds still trigger updates.
    let appBuild: String?
    /// Which optional access the phone app currently holds, keyed like `bt`, `notif`.
    let permissions: [String: Bool]
    /// Material You wallpaper palette reported by the phone, nil when omitted.
    let theme: PhoneTheme?

    init(
        batteryPct: Int?,
        isCharging: Bool,
        ringerMode: RingerMode?,
        dndFilter: Int? = nil,
        notificationCount: Int,
        deviceName: String? = nil,
        isScreenOn: Bool? = nil,
        isLocked: Bool? = nil,
        foregroundApp: String? = nil,
        previousApp: String? = nil,
        topUsedApps: [PhoneUsedApp] = [],
        appVersionCode: Int? = nil,
        appVersionName: String? = nil,
        appBuild: String? = nil,
        permissions: [String: Bool] = [:],
        theme: PhoneTheme? = nil
    ) {
        self.batteryPct = batteryPct.map { min(100, max(0, $0)) }
        self.isCharging = isCharging
        self.ringerMode = ringerMode
        self.dndFilter = dndFilter
        self.notificationCount = max(0, notificationCount)
        self.deviceName = deviceName
        self.isScreenOn = isScreenOn
        self.isLocked = isLocked
        self.foregroundApp = foregroundApp
        self.previousApp = previousApp
        self.topUsedApps = topUsedApps
        self.appVersionCode = appVersionCode
        self.appVersionName = appVersionName
        self.appBuild = appBuild
        self.permissions = permissions
        self.theme = theme
    }

    init?(cborData: Data) {
        guard let dict = (try? CborCodec.decode(cborData)) as? [String: Any] else { return nil }
        let bat = (dict["bat"] as? Int64).map(Int.init)
        let chg = (dict["chg"] as? Bool) ?? false
        let rngVal = (dict["rng"] as? Int64).map(Int.init) ?? -1
        let dnd = (dict["dnd"] as? Int64).map(Int.init)
        let nc = (dict["nc"] as? Int64).map(Int.init) ?? 0
        let rawName = (dict["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (rawName?.isEmpty == false) ? rawName : nil
        let screen = dict["scr"] as? Bool
        let locked = dict["lck"] as? Bool
        let rawFg = (dict["fg"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fg = (rawFg?.isEmpty == false) ? rawFg : nil
        let rawPrev = (dict["prev"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prev = (rawPrev?.isEmpty == false) ? rawPrev : nil
        let used: [PhoneUsedApp] = ((dict["used"] as? [[String: Any]]) ?? []).compactMap { item in
            guard let pkg = (item["pkg"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !pkg.isEmpty else { return nil }
            let rawLabel = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (rawLabel?.isEmpty == false) ? rawLabel : nil
            let mins = (item["min"] as? Int64).map(Int.init) ?? 0
            return PhoneUsedApp(
                package: pkg,
                label: label ?? pkg,
                foregroundMinutes: max(0, mins))
        }
        let versionCode = (dict["vc"] as? Int64).map(Int.init)
        let rawVersion = (dict["ver"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let versionName = (rawVersion?.isEmpty == false) ? rawVersion : nil
        let rawBuild = (dict["bld"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let appBuild = (rawBuild?.isEmpty == false) ? rawBuild : nil
        let perms = (dict["perm"] as? [String: Any])?.compactMapValues { $0 as? Bool } ?? [:]
        let theme = (dict["thm"] as? [String: Any]).flatMap { PhoneTheme(cborDict: $0) }

        let ringer: RingerMode?
        switch rngVal {
        case 0: ringer = .silent
        case 1: ringer = .vibrate
        case 2: ringer = .normal
        default: ringer = nil
        }

        self.init(
            batteryPct: bat,
            isCharging: chg,
            ringerMode: ringer,
            dndFilter: dnd,
            notificationCount: nc,
            deviceName: name,
            isScreenOn: screen,
            isLocked: locked,
            foregroundApp: fg,
            previousApp: prev,
            topUsedApps: Array(used.prefix(10)),
            appVersionCode: versionCode,
            appVersionName: versionName,
            appBuild: appBuild,
            permissions: perms,
            theme: theme
        )
    }
}

/// Phone-reported ADB capability & endpoint state over `CB04`.
enum AdbState: Equatable, Sendable {
    case unknown
    case active(Endpoint)
    case ready(ip: String)
    case noShizukuApp
    case shizukuStopped
    case shizukuNoPermission
    case noWifi
    case error

    var isSupported: Bool {
        switch self {
        case .active, .ready: return true
        default: return false
        }
    }

    var endpoint: Endpoint? {
        switch self {
        case .active(let ep): return ep
        case .ready(let ip): return ip == "0.0.0.0" ? nil : Endpoint(ip: ip, port: 0)
        default: return nil
        }
    }

    var statusSummary: String {
        switch self {
        case .unknown: return "Checking ADB support…"
        case .active(let ep): return "Listening on \(ep.address)"
        case .ready: return "Ready (Shizuku active)"
        case .noShizukuApp: return "No Shizuku service found; start Shizuku or Sui"
        case .shizukuStopped: return "Start Shizuku on phone to enable"
        case .shizukuNoPermission: return "Authorize AdbBle in Shizuku"
        case .noWifi: return "Connect phone to Wi-Fi"
        case .error: return "Could not start Wireless ADB"
        }
    }

    var failureMessage: String {
        switch self {
        case .noShizukuApp: return "No Shizuku-compatible service is active on phone"
        case .shizukuStopped: return "Shizuku is not running on phone"
        case .shizukuNoPermission: return "Authorize AdbBle in Shizuku on phone"
        case .noWifi: return "Phone is not connected to Wi-Fi"
        case .error, .ready, .unknown:
            return "Could not start Wireless ADB on phone (check Wi-Fi & Developer Options)"
        case .active:
            return ""
        }
    }

    static func wifiIp(controlPayload data: Data) -> String? {
        guard data.count >= 7 else { return nil }
        let bytes = [UInt8](data)
        let ip = "\(bytes[3]).\(bytes[4]).\(bytes[5]).\(bytes[6])"
        return ip == "0.0.0.0" ? nil : ip
    }

    init?(controlPayload data: Data) {
        guard data.count >= 7 else { return nil }
        let bytes = [UInt8](data)
        let status = bytes[0]
        let port = Int(bytes[1]) << 8 | Int(bytes[2])
        let ip = "\(bytes[3]).\(bytes[4]).\(bytes[5]).\(bytes[6])"

        switch status {
        case 0x01 where port > 0 && ip != "0.0.0.0":
            self = .active(Endpoint(ip: ip, port: port))
        case 0x02:
            self = .ready(ip: ip)
        case 0x03:
            self = .noShizukuApp
        case 0x04:
            self = .shizukuStopped
        case 0x05:
            self = .shizukuNoPermission
        case 0x06:
            self = .noWifi
        default:
            self = .error
        }
    }
}
