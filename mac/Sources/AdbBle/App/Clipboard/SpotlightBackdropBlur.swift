import SwiftUI
import AppKit

struct SpotlightBackdropBlur: NSViewRepresentable {
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> SpotlightBlurView {
        let view = SpotlightBlurView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = true
        view.appearance = NSAppearance(named: .darkAqua)
        view.cornerRadius = cornerRadius
        return view
    }

    func updateNSView(_ nsView: SpotlightBlurView, context: Context) {
        nsView.cornerRadius = cornerRadius
    }
}
