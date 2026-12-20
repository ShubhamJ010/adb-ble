import CoreGraphics
import Foundation

/// Pure state machine for trackpad indirect-touch gestures over the mirror
/// window:
/// - Three-finger tap (peak 3 fingers, minimal drift, quick lift) -> `.threeFingerTap`
/// - Two-finger hold (2 fingers still for `holdDuration`) -> arms/fires `.twoFingerHold`
/// - Two-finger swipe (peak 2 fingers, mostly horizontal or mostly vertical,
///   past `swipeThreshold`) -> `.twoFingerSwipe(dx:dy:)` on lift
///   (dx < 0 = left, dy > 0 = up in trackpad normalized coordinates)

/// Two-finger *tap* is additionally handled via `NSEvent.rightMouseDown` in
/// `MirrorPanelController` because macOS turns a two-finger tap into a
/// synthetic secondary click when "Secondary click" is enabled.
struct MirrorTouchGestureState {
    struct TouchSample: Equatable {
        let id: AnyHashable
        let position: CGPoint
    }

    enum Event: Equatable {
        case threeFingerTap
        /// Average finger travel (normalized trackpad units); dx negative =
        /// left, dy positive = up (normalized origin is the lower-left).
        case twoFingerSwipe(dx: CGFloat, dy: CGFloat)
    }

    enum HoldAction: Equatable {
        case none
        case arm
        case cancel
    }

    static let maxTapDuration: TimeInterval = 0.45
    static let holdDuration: TimeInterval = 0.45
    /// Normalized trackpad coordinate drift (0...1 across the trackpad surface).
    static let maxDrift: CGFloat = 0.04
    /// Horizontal travel (normalized trackpad units) that counts as a swipe.
    static let swipeThreshold: CGFloat = 0.12

    private(set) var peakCount = 0
    private var initialPositions: [AnyHashable: CGPoint] = [:]
    private var latestPositions: [AnyHashable: CGPoint] = [:]
    private(set) var moved = false
    private var gestureStart: TimeInterval?
    private(set) var holdArmed = false
    private(set) var holdFired = false

    /// Updates state from the currently touching fingers (`touches(matching: .touching)`).
    mutating func update(
        touching: [TouchSample],
        at timestamp: TimeInterval
    ) -> (event: Event?, hold: HoldAction) {
        if touching.isEmpty {
            let firedTap = isThreeFingerTap(at: timestamp)
            let swipe = twoFingerSwipeDelta()
            let hold: HoldAction = holdArmed ? .cancel : .none
            reset()
            if firedTap { return (.threeFingerTap, hold) }
            if let swipe { return (.twoFingerSwipe(dx: swipe.x, dy: swipe.y), hold) }
            return (nil, hold)
        }

        if gestureStart == nil {
            gestureStart = timestamp
        }
        if touching.count > peakCount {
            peakCount = touching.count
        }

        for sample in touching {
            latestPositions[sample.id] = sample.position
            if let origin = initialPositions[sample.id] {
                let dx = sample.position.x - origin.x
                let dy = sample.position.y - origin.y
                if hypot(dx, dy) > Self.maxDrift {
                    moved = true
                }
            } else {
                initialPositions[sample.id] = sample.position
            }
        }

        if touching.count == 2 && peakCount == 2 && !moved && !holdFired {
            if !holdArmed {
                holdArmed = true
                return (nil, .arm)
            }
            return (nil, .none)
        }

        if holdArmed {
            holdArmed = false
            return (nil, .cancel)
        }
        return (nil, .none)
    }

    mutating func markHoldFired() {
        holdArmed = false
        holdFired = true
    }

    mutating func cancelHold() {
        moved = true
        holdArmed = false
    }

    mutating func reset() {
        peakCount = 0
        initialPositions.removeAll()
        latestPositions.removeAll()
        moved = false
        gestureStart = nil
        holdArmed = false
        holdFired = false
    }

    private func isThreeFingerTap(at timestamp: TimeInterval) -> Bool {
        guard peakCount == 3, !moved, let start = gestureStart else { return false }
        return (timestamp - start) <= Self.maxTapDuration
    }

    /// Average travel of a two-finger swipe, nil unless the gesture stayed at
    /// two fingers, did not fire a hold, and moved mostly on one axis.
    private func twoFingerSwipeDelta() -> CGPoint? {
        guard peakCount == 2, !holdFired, initialPositions.count == 2 else { return nil }
        var sumX: CGFloat = 0
        var sumY: CGFloat = 0
        var count = 0
        for (id, origin) in initialPositions {
            guard let latest = latestPositions[id] else { continue }
            sumX += latest.x - origin.x
            sumY += latest.y - origin.y
            count += 1
        }
        guard count == 2 else { return nil }
        let dx = sumX / CGFloat(count)
        let dy = sumY / CGFloat(count)
        let absX = abs(dx)
        let absY = abs(dy)
        guard max(absX, absY) >= Self.swipeThreshold else { return nil }
        guard absX > 1.5 * absY || absY > 1.5 * absX else { return nil }
        return CGPoint(x: dx, y: dy)
    }
}
