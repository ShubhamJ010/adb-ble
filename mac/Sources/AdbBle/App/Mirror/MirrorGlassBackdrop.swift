import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI

struct MirrorGlassBackdrop: View {
    let tint: Color

    var body: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .overlay(Color.black.opacity(0.62))
            .overlay(tint.opacity(0.08))
            .environment(\.colorScheme, .dark)
    }
}
