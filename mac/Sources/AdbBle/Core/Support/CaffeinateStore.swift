import AdbBleControl
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import Observation

@Observable
final class CaffeinateStore {
    static let defaultTTL = 600
    static let maxTTL = 1800

    var expiresAt: Date?
    @ObservationIgnored var assertionID: UInt32 = 0
    @ObservationIgnored var timerWork: DispatchWorkItem?
    /// Assertion factory, injectable so tests never depend on a real
    /// IOPM assertion succeeding on the host (CI runners can refuse it).
    @ObservationIgnored var assertionProvider: () -> UInt32? = CaffeinateStore.defaultAssertion

    @ObservationIgnored private let isBleConnected: () -> Bool
    @ObservationIgnored private let isScreenLocked: () -> Bool
    @ObservationIgnored private let log: (String) -> Void

    init(
        isBleConnected: @escaping () -> Bool,
        isScreenLocked: @escaping () -> Bool,
        log: @escaping (String) -> Void
    ) {
        self.isBleConnected = isBleConnected
        self.isScreenLocked = isScreenLocked
        self.log = log
    }

    var isActive: Bool {
        expiresAt != nil
    }

    static func defaultAssertion() -> IOPMAssertionID? {
        var assertionID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "AdbBle AI agent display awake" as CFString,
            &assertionID
        )
        return status == kIOReturnSuccess ? assertionID : nil
    }

    struct Grant {
        let expiresAt: Date
        let ttlSeconds: Int
        let clamped: Bool
    }

    struct Failure: Error {
        let code: String
        let message: String
        let exitCode: Int32

        var controlError: ControlError {
            ControlError(code: code, message: message, exitCode: exitCode)
        }
    }

    /// Idempotently acquires or refreshes the display-awake assertion for at most 30 minutes.
    func start(requestedTTL: Int?) -> Result<Grant, Failure> {
        guard isBleConnected() else {
            return .failure(Failure(
                code: "ble_disconnected",
                message: "Phone BLE link is not connected",
                exitCode: 3
            ))
        }
        guard !isScreenLocked() else {
            return .failure(Failure(
                code: "screen_locked",
                message: "Mac screen is locked; unlock before keeping display awake",
                exitCode: 1
            ))
        }

        let rawTTL = requestedTTL ?? Self.defaultTTL
        let ttl = min(Self.maxTTL, max(1, rawTTL))
        let clamped = requestedTTL != nil && rawTTL != ttl

        if assertionID == 0 {
            guard let assertionID = assertionProvider() else {
                return .failure(Failure(
                    code: "caffeinate_failed",
                    message: "IOPMAssertionCreateWithName failed",
                    exitCode: 1
                ))
            }
            self.assertionID = assertionID
        }

        timerWork?.cancel()
        let expiresAt = Date().addingTimeInterval(TimeInterval(ttl))
        self.expiresAt = expiresAt

        let work = DispatchWorkItem { [weak self] in
            self?.stop(reason: "TTL expired")
        }
        timerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(ttl), execute: work)

        log("caffeinate · display awake for \(ttl)s")
        return .success(Grant(expiresAt: expiresAt, ttlSeconds: ttl, clamped: clamped))
    }

    /// Immediately releases the display-awake assertion and cancels the TTL timer.
    func stop(reason: String? = nil) {
        let wasActive = expiresAt != nil || assertionID != 0 || timerWork != nil
        timerWork?.cancel()
        timerWork = nil
        expiresAt = nil

        if assertionID != 0 {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
        }

        if wasActive, let reason {
            log("caffeinate · off (\(reason))")
        }
    }
}
