import AppKit
import Carbon.HIToolbox
import CoreServices
import SwiftUI

final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
