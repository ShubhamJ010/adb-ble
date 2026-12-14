import CoreGraphics
import Foundation

/// Pure state machine for trackpad indirect-touch gestures over the mirror
/// window:
/// - Three-finger tap (peak 3 fingers, minimal drift, quick lift) -> `.threeFingerTap`
/// - Two-finger hold (2 fingers still for `holdDuration`) -> arms/fires `.twoFingerHold`
///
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

    private(set) var peakCount = 0
    private var initialPositions: [AnyHashable: CGPoint] = [:]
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
            let hold: HoldAction = holdArmed ? .cancel : .none
            reset()
            return (firedTap ? .threeFingerTap : nil, hold)
        }

        if gestureStart == nil {
            gestureStart = timestamp
        }
        if touching.count > peakCount {
            peakCount = touching.count
        }

        for sample in touching {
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
        moved = false
        gestureStart = nil
        holdArmed = false
        holdFired = false
    }

    private func isThreeFingerTap(at timestamp: TimeInterval) -> Bool {
        guard peakCount == 3, !moved, let start = gestureStart else { return false }
        return (timestamp - start) <= Self.maxTapDuration
    }
}
