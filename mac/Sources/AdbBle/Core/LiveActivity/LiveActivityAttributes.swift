import ActivityKit
import Foundation

/// Shared location of the artwork the widget extension reads.
///
/// The widget extension is sandboxed and has no network, so the main app
/// (unsandboxed) writes a resized copy of the caller photo into the
/// extension's own container:
/// `~/Library/Containers/<widget bundle id>/Data/Library/Application Support/LiveActivityArt/<file>`.
/// Activity state carries only the photo hash (total state stays under 4 KB);
/// the widget reads the file by name. Proper App Groups need a signed team
/// entitlement, which this ad-hoc build does not have.
@available(macOS 27.3, *)
enum LiveActivityArt {
    static let widgetBundleID = "in.sj010.adbble.mac.liveactivities"
    static let directoryName = "LiveActivityArt"

    static func fileName(kind: String, hash: String) -> String? {
        // Both parts become one path component; neither may escape the
        // art directory (kind is a literal at every call site today).
        func isSafe(_ s: String) -> Bool {
            !s.isEmpty && s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
        guard isSafe(kind), isSafe(hash) else { return nil }
        return "\(kind)-\(hash).png"
    }

    /// Directory inside the widget extension's container (widget side).
    static func directoryInWidgetContainer() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Data root of the widget extension's container. The system creates the
    /// container the first time the extension runs, so this can be absent on
    /// the very first activity; callers retry until it exists.
    static func widgetContainerData() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/\(widgetBundleID)/Data", isDirectory: true)
    }

    /// Same directory by absolute path (main-app side, unsandboxed). Nil until
    /// the system has created the widget container.
    static func directoryFromMainApp() -> URL? {
        let data = widgetContainerData()
        guard FileManager.default.fileExists(atPath: data.path) else { return nil }
        return data.appendingPathComponent("Library/Application Support/\(directoryName)", isDirectory: true)
    }

    /// True when the main app has already written this artwork file.
    static func artExists(kind: String, hash: String) -> Bool {
        guard let fileName = fileName(kind: kind, hash: hash),
              let directory = directoryFromMainApp() else { return false }
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent(fileName).path)
    }
}

/// Phase strings shared by the manager and the widget views.
@available(macOS 27.3, *)
enum CallActivityPhase {
    static let ringing = "ringing"
    static let active = "active"
}

@available(macOS 27.3, *)
enum TransferActivityPhase {
    static let progress = "progress"
    static let installing = "installing"
    static let awaitingAcceptance = "awaitingAcceptance"
    static let succeeded = "succeeded"
    static let failed = "failed"
}

@available(macOS 27.3, *)
struct CallActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// `CallActivityPhase.ringing` | `active`
        var phase: String
        /// Ringing start while ringing; answer time once active.
        var startedAt: Date
        /// Photo hash; changes are rare but stay in state so the activity
        /// never needs to be restarted when the photo arrives.
        var contactHash: String?
        /// True once the resized photo exists in the widget container.
        var hasArt: Bool
        /// Seconds since `startedAt`, pushed 1x/s by the manager. Mac
        /// compact snapshots ignore timer layers/timelines/symbol effects,
        /// so timer + waveform are rendered from this tick instead.
        var tick: Int = 0
    }

    var callerName: String
    /// Empty when the caller is not in the contacts.
    var callerNumber: String
}

@available(macOS 27.3, *)
struct TransferActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// See `TransferActivityPhase`.
        var phase: String
        var percent: Int
        var fraction: Double
        var statusText: String
        var detailText: String
        var totalBytes: Int64
        /// A sent `.apk` still offers the one-tap Install action.
        var hasInstall: Bool
    }

    var transferID: String
    var displayName: String
    var isIncoming: Bool
    var isFolder: Bool
}
