import Foundation

/// One live share transfer, rendered by the floating transfer pill (ADR-008).
///
/// The pill is the only transfer UI: a long capsule while bytes move, then a
/// compact result capsule with a retry path when a transfer fails.
struct TransferState: Equatable, Identifiable {
    enum Direction: Equatable {
        case incoming
        case outgoing
    }

    enum Phase: Equatable {
        /// Bytes are moving; `fraction` drives the progress bar.
        case progress
        /// An on-demand ADB install is running; no byte progress to show.
        case installing
        /// Offline batch waits for the user to accept or reject it.
        case awaitingAcceptance
        case succeeded
        case failed(String)
    }

    let id = UUID()
    var direction: Direction
    var displayName: String
    var isFolder: Bool
    var itemCount: Int
    var totalBytes: Int64
    var completedBytes: Int64
    var phase: Phase
    /// What the pill's Finder button reveals once the transfer finished.
    var savedURL: URL?
    /// A sent `.apk` waiting for the pill's one-tap Install action.
    var installURL: URL?
    /// `/sdcard`-relative path of that APK on the phone, when the send
    /// already landed it there: Install then needs no re-upload.
    var installRemotePath: String?

    init(
        direction: Direction,
        displayName: String,
        isFolder: Bool,
        itemCount: Int,
        totalBytes: Int64 = 0,
        completedBytes: Int64 = 0,
        phase: Phase,
        savedURL: URL? = nil,
        installURL: URL? = nil,
        installRemotePath: String? = nil
    ) {
        self.direction = direction
        self.displayName = displayName
        self.isFolder = isFolder
        self.itemCount = itemCount
        self.totalBytes = totalBytes
        self.completedBytes = completedBytes
        self.phase = phase
        self.savedURL = savedURL
        self.installURL = installURL
        self.installRemotePath = installRemotePath
    }

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(completedBytes) / Double(totalBytes)))
    }

    var percent: Int { Int((fraction * 100).rounded()) }

    var isActive: Bool {
        phase == .progress || phase == .installing
    }

    var isIncoming: Bool {
        direction == .incoming
    }

    var statusText: String {
        switch phase {
        case .progress:
            let verb = direction == .incoming ? "Receiving" : "Sending"
            guard totalBytes > 0 else { return "\(verb)…" }
            return "\(verb) · \(percent)%"
        case .installing:
            return "Installing…"
        case .awaitingAcceptance:
            let size = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            return itemCount > 1 ? "\(itemCount) items · \(size)" : size
        case .succeeded:
            return direction == .incoming ? "Saved" : "Sent"
        case .failed:
            return "Failed"
        }
    }

    /// Second line of the finished capsule: where it went.
    var successDetail: String {
        switch direction {
        case .incoming: return "Saved to Downloads"
        case .outgoing: return "Sent to Android"
        }
    }

    /// Second line of the failed capsule: why, in the pill's one short line.
    var failureDetail: String {
        guard case .failed(let message) = phase, !message.isEmpty else { return "Failed" }
        return message
    }
}

/// Throttles transfer progress pushes so a fast link never floods the main
/// thread with one update per network chunk.
final class TransferProgressGate {
    private let lock = NSLock()
    private var lastPush: TimeInterval = 0
    private let interval: TimeInterval

    init(interval: TimeInterval = 0.05) {
        self.interval = interval
    }

    func admits() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPush >= interval else { return false }
        lastPush = now
        return true
    }

    func reset() {
        lock.lock()
        lastPush = 0
        lock.unlock()
    }
}
