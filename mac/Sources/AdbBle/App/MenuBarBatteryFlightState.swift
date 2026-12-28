import AppKit
import QuartzCore
import SwiftUI

@Observable
final class MenuBarBatteryFlightState {
    /// Measured rect of the big `33%` readout inside `menuRoot` (flipped, top-left origin).
    var targetRectInRoot: CGRect = .zero
    /// True while the flying overlay owns the battery readout so no double text appears.
    var isFlightHidden: Bool = false
}
