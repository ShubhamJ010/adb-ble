import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI

struct MirrorVideoCanvas: View {
    let session: MirrorSession
    let roundCorners: Bool
    let isPaused: Bool

    var body: some View {
        if isPaused {
            // Stop observing 60fps `latestFrame` updates and release the
            // decoded CGImage backing layer while pocketed or covered by a
            // static sleep/lock overlay.
            Color.black.opacity(0.01)
        } else if let frame = session.latestFrame {
            MirrorVideoView(buffer: frame, roundCorners: roundCorners, isPaused: false)
        } else {
            Color.black.opacity(0.01)
        }
    }
}
