import AppKit
import Observation
import SwiftUI

struct HitViewLocator: NSViewRepresentable {
    let onResolve: (NSView?) -> Void

    func makeNSView(context: Context) -> LocatorView {
        let view = LocatorView()
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: LocatorView, context: Context) {
        nsView.onResolve = onResolve
        onResolve(nsView)
    }

    final class LocatorView: NSView {
        var onResolve: ((NSView?) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onResolve?(self)
        }
    }
}
