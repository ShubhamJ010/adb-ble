import AdbBleControl
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

extension AppModel {
    static let defaultCaffeinateTTL = 600
    static let maxCaffeinateTTL = 1800

    var isCaffeinateActive: Bool {
        caffeinateExpiresAt != nil
    }

    static func defaultCaffeinateAssertion() -> IOPMAssertionID? {
        var assertionID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "AdbBle AI agent display awake" as CFString,
            &assertionID
        )
        return status == kIOReturnSuccess ? assertionID : nil
    }

    static func defaultScreenLockedCheck() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    struct CaffeinateGrant {
        let expiresAt: Date
        let ttlSeconds: Int
        let clamped: Bool
    }

    struct CaffeinateFailure: Error {
        let code: String
        let message: String
        let exitCode: Int32

        var controlError: ControlError {
            ControlError(code: code, message: message, exitCode: exitCode)
        }
    }

    /// Idempotently acquires or refreshes the display-awake assertion for at most 30 minutes.
    func startCaffeinate(requestedTTL: Int?) -> Result<CaffeinateGrant, CaffeinateFailure> {
        guard isGattConnected else {
            return .failure(CaffeinateFailure(
                code: "ble_disconnected",
                message: "Phone BLE link is not connected",
                exitCode: 3
            ))
        }
        guard !screenLockedProvider() else {
            return .failure(CaffeinateFailure(
                code: "screen_locked",
                message: "Mac screen is locked; unlock before keeping display awake",
                exitCode: 1
            ))
        }

        let rawTTL = requestedTTL ?? Self.defaultCaffeinateTTL
        let ttl = min(Self.maxCaffeinateTTL, max(1, rawTTL))
        let clamped = requestedTTL != nil && rawTTL != ttl

        if caffeinateAssertionID == 0 {
            guard let assertionID = caffeinateAssertionProvider() else {
                return .failure(CaffeinateFailure(
                    code: "caffeinate_failed",
                    message: "IOPMAssertionCreateWithName failed",
                    exitCode: 1
                ))
            }
            caffeinateAssertionID = assertionID
        }

        caffeinateTimerWork?.cancel()
        let expiresAt = Date().addingTimeInterval(TimeInterval(ttl))
        caffeinateExpiresAt = expiresAt

        let work = DispatchWorkItem { [weak self] in
            self?.stopCaffeinate(reason: "TTL expired")
        }
        caffeinateTimerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(ttl), execute: work)

        appendLog("caffeinate · display awake for \(ttl)s")
        return .success(CaffeinateGrant(expiresAt: expiresAt, ttlSeconds: ttl, clamped: clamped))
    }

    /// Immediately releases the display-awake assertion and cancels the TTL timer.
    func stopCaffeinate(reason: String? = nil) {
        let wasActive = caffeinateExpiresAt != nil || caffeinateAssertionID != 0 || caffeinateTimerWork != nil
        caffeinateTimerWork?.cancel()
        caffeinateTimerWork = nil
        caffeinateExpiresAt = nil

        if caffeinateAssertionID != 0 {
            IOPMAssertionRelease(caffeinateAssertionID)
            caffeinateAssertionID = 0
        }

        if wasActive, let reason {
            appendLog("caffeinate · off (\(reason))")
        }
    }
}
