import ActivityKit
import AppKit
import Foundation
import Observation
import OSLog

let liveActivityLog = Logger(subsystem: "in.sj010.adbble.mac", category: "LiveActivity")

// shortcut: NO_LIVE_ACTIVITIES builds pills-only on pre-27.3 SDKs (CI runners without SDK 27.3); drop guards when hosted runners ship Xcode 27.3.
#if !NO_LIVE_ACTIVITIES
/// Mac-side owner of the two Live Activities (call, transfer) on macOS 27.3+.
///
/// Mirrors the custom pills: one activity per feature, updated in place, ended
/// when the feature ends. On 27.3+ pills never show (gated in `AdbBleApp`),
/// so a disabled/refused/hidden activity simply has no card UI; pills are
/// the pre-27.3 fallback only.

@available(macOS 27.3, *)
@MainActor
final class LiveActivityManager {
    let model: AppModel
    /// Called after any sync that may have changed pill suppression.
    var onStateChanged: (() -> Void)?

    var callActivity: Activity<CallActivityAttributes>?
    var transferActivity: Activity<TransferActivityAttributes>?

    var lastCallContent: CallActivityAttributes.ContentState?
    var lastTransferContent: TransferActivityAttributes.ContentState?

    /// Latches set when the user hides/dismisses an activity, so it is not
    /// restarted against their choice. Cleared when the feature ends or a new
    /// call/transfer arrives.
    var dismissedCall = false
    // nonisolated(unsafe): read by the pill gate's nonisolated predicate;
    // written only on the main actor (sync/dismissal paths).
    nonisolated(unsafe) var dismissedTransferID: String?

    /// Identity of the call the current activity belongs to. A new call resets
    /// timers and latches.
    var callIdentity: String?
    var ringingStartedAt: Date?
    var callAnsweredAt: Date?

    /// A start the system refused for the current call/transfer is not retried
    /// for that same instance: repeated foreground activation would steal focus
    /// from whatever the person is doing. The pill owns the UI instead.
    var callStartRefused = false
    nonisolated(unsafe) var transferStartRefusedID: String?

    /// How long a resting transfer card stays before it closes itself.
    /// Nil while the transfer is still moving or awaiting a decision.
    var terminalEndGeneration: UUID?
    var terminalEndTransferID: String?

    nonisolated(unsafe) var activitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled

    var artHash: String?
    var artTask: Task<Void, Never>?
    var callTickTask: Task<Void, Never>?

    var syncInProgress = false
    var syncDirty = false

    init(model: AppModel) {
        self.model = model
    }

}
#endif
