import Foundation

/// Trackpad-to-phone scroll calibration: one place for the gain, the
/// per-event cap and the direction rules.
///
/// The mapping follows the finger, not the wheel: a two-finger swipe up on
/// the trackpad scrolls the phone as a thumb swipe up would (content moves
/// up), and the same for left/right. It therefore normalizes
/// `isDirectionInvertedFromDevice`, so the user's "natural scrolling"
/// setting never flips the phone gesture.
///
/// `scrollingDelta` is in points for a trackpad (precise) and in notch
/// units for a classic wheel (non-precise). Points convert with
/// `pointsPerUnit`; wheel notches pass through 1:1.
struct MirrorScrollMapper {
    /// Trackpad points per one Android scroll unit (≈ one wheel notch).
    /// Smaller = faster scrolling. Tune here, not in the view.
    var pointsPerUnit: Double = 50
    /// Hard cap per event, so a fast flick cannot jump the list.
    var maxUnitsPerEvent: Double = 2
    /// macOS keeps sending momentum events after the fingers lift; scale
    /// them down so the phone decelerates instead of overshooting.
    var momentumScale: Double = 0.5
    /// Single knob for a flipped horizontal axis (Android wheel sign).
    var horizontalSign: Double = 1
    /// Below this the event is noise: drop it instead of sending a scroll.
    var minimumUnits: Double = 0.01

    /// Two-finger trackpad motion is replayed as a finger swipe, not a wheel
    /// scroll (the launcher needs a real swipe). Video pixels per trackpad
    /// point; smaller = shorter swipe for the same hand movement.
    static let pixelsPerPoint = 1.6
    /// Movement below this is not a swipe yet, so a two-finger tap stays
    /// silent instead of becoming a stray touch.
    static let swipeSlopPixels = 6.0

    /// Pinch: starting half-distance between the two phone fingers, in video
    /// pixels, and the limits of the scale the trackpad pinch can reach.
    static let pinchBaseHalfPixels = 110.0
    static let pinchMinScale = 0.3
    static let pinchMaxScale = 5.0

    /// One trackpad/scroll event to phone scroll units. `inverted` is
    /// `NSEvent.isDirectionInvertedFromDevice`.
    func units(
        deltaX: Double,
        deltaY: Double,
        inverted: Bool,
        precise: Bool,
        momentum: Bool
    ) -> (h: Double, v: Double) {
        // Physical finger movement: up and right are positive.
        let physicalX = inverted ? -deltaX : deltaX
        let physicalY = inverted ? -deltaY : deltaY
        // Phone vscroll sign: negative moves content up (thumb swipe up).
        // Verified on device — the positive branch scrolled the wrong way.
        var v = -(precise ? physicalY / pointsPerUnit : physicalY)
        var h = -(precise ? physicalX / pointsPerUnit : physicalX) * horizontalSign
        if momentum {
            v *= momentumScale
            h *= momentumScale
        }
        v = min(max(v, -maxUnitsPerEvent), maxUnitsPerEvent)
        h = min(max(h, -maxUnitsPerEvent), maxUnitsPerEvent)
        if abs(v) < minimumUnits { v = 0 }
        if abs(h) < minimumUnits { h = 0 }
        return (h, v)
    }
}
