import AppKit
import Observation
import SwiftUI

struct StreamButtonPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.90 : 1)
            .animation(
                reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.58),
                value: configuration.isPressed
            )
    }
}

/// Liquid Glass orb and label for the phone's current sound profile.
