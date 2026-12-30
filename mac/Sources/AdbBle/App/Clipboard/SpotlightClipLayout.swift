import Foundation
import CoreGraphics
enum SpotlightClipLayout {
    static let contentWidth: CGFloat = 512
    static let horizontalBleed: CGFloat = 44
    static let topBleed: CGFloat = 36
    static let bottomBleed: CGFloat = 44
    static let headerHeight: CGFloat = 86
    static let headerGap: CGFloat = 12
    static let maxBodyHeight: CGFloat = 500
    static let emptyBodyHeight: CGFloat = 160
    static let rowHeight: CGFloat = 62
    static var minBodyHeight: CGFloat { rowHeight + bodyPadding * 2 }
    static let bodyPadding: CGFloat = 10
    static let bodyCornerRadius: CGFloat = 36

    // Staggered open/close timing shared by the panel controller.
    // Open: header enters first, body follows 60ms later.
    // Close: body retracts first, header follows 50ms later.
    static let bodyOpenDelay: TimeInterval = 0.06
    static let headerCloseDuration: TimeInterval = 0.18
    static let headerCloseDelay: TimeInterval = 0.05
    static let totalCloseDuration: TimeInterval = headerCloseDelay + headerCloseDuration + 0.04
    static let resizeDuration: TimeInterval = 0.24

    static var canvasWidth: CGFloat { contentWidth + horizontalBleed * 2 }

    static func bodyHeight(itemCount: Int) -> CGFloat {
        guard itemCount > 0 else { return emptyBodyHeight }
        let rows = CGFloat(itemCount) * rowHeight + bodyPadding * 2
        return min(maxBodyHeight, max(minBodyHeight, rows))
    }

    static func canvasHeight(itemCount: Int) -> CGFloat {
        topBleed + headerHeight + headerGap + bodyHeight(itemCount: itemCount) + bottomBleed
    }

    static var maxCanvasHeight: CGFloat {
        topBleed + headerHeight + headerGap + maxBodyHeight + bottomBleed
    }
}
