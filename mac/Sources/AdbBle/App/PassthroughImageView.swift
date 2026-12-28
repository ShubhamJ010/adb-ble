import AppKit
import Carbon.HIToolbox
import CoreServices
import SwiftUI

final class PassthroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
