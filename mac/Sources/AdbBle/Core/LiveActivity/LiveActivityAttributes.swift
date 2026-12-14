import ActivityKit
import Foundation

/// Shared constants for Live Activity artwork files.
///
/// The widget extension is sandboxed and has no network, so the main app
/// (unsandboxed) writes a resized copy of each artwork image into the
/// extension's own container:
/// `~/Library/Containers/<widget bundle id>/Data/Library/Application Support/LiveActivityArt/<file>`.
/// Attributes/ContentState carry only the hash string (total state ≤ 4 KB);
/// the widget views read the file by name. Proper App Groups need a
/// sandboxed main app — out of scope for this prototype.
enum LiveActivityArt {
    static let widgetBundleID = "in.sj010.adbble.mac.liveactivities"
    static let directoryName = "LiveActivityArt"

    static func fileName(kind: String, hash: String) -> String? {
        guard !hash.isEmpty, hash.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            return nil
        }
        return "\(kind)-\(hash).png"
    }

    /// Directory inside the widget extension's container (widget side).
    static func directoryInWidgetContainer() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Same directory by absolute path (main-app side, unsandboxed).
    static func directoryFromMainApp() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/\(widgetBundleID)/Data/Library/Application Support/\(directoryName)", isDirectory: true)
    }
}

@available(macOS 27.3, *)
struct CallActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// "ringing" | "active"
        var phase: String
        /// Ringing start while ringing; answer time once active.
        var startedAt: Date
    }

    var callerName: String
    var callerNumber: String
    var contactHash: String?
}

@available(macOS 27.3, *)
struct TransferActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// progress | installing | awaitingAcceptance | succeeded | failed
        var phase: String
        var percent: Int
        var fraction: Double
        var statusText: String
        var detailText: String
        var completedBytes: Int64
        var totalBytes: Int64
        var hasInstall: Bool
    }

    var transferID: String
    var displayName: String
    var isIncoming: Bool
    var isFolder: Bool
}

@available(macOS 27.3, *)
extension TransferActivityAttributes.ContentState {
    var remainingBytes: Int64 { max(0, totalBytes - completedBytes) }
}
