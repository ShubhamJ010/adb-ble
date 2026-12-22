import SwiftUI

/// Vertical offset of the clip card in the Device shade coordinate space.
struct DeviceClipTopKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
