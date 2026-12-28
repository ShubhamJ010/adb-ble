import AppKit
import QuartzCore
import SwiftUI

final class MenuBarDisplayLinkProxy: NSObject {
    weak var target: MenuBarPanelController?

    @objc func step(_ link: CADisplayLink) {
        target?.displayStep(link)
    }
}
