import AdbBleControl
import Foundation

/// One stored idempotency slot: terminal response + the params fingerprint
/// it ran with + when it ran (TTL below). Same key with different params
/// conflicts instead of silently replaying the wrong result.
extension AppModel {

    /// Replay window for `--idempotency-key`. Past this a retry re-executes.
    static let controlIdempotencyTTL: TimeInterval = 600
    static let controlIdempotencyCapacity = 128

    // MARK: - AI Agentic Control Server

    /// Cadence of the `control.sock` health check while agent control is on.
    /// Wake/activation ensures heal at lifecycle boundaries; this covers an
    /// unlink while the app sits awake, which neither trigger observes.
    static let controlEnsureInterval: TimeInterval = 30

}
