import AppKit
import Foundation

/// Menu-bar icon drag target: drop files to send to the phone.
final class StatusDropView: NSView {
    var onOpen: (() -> Void)?
    var onFiles: (([URL]) -> Void)?
    /// Files a drag is holding while it hovers the icon.
    var onDragEnter: (([URL]) -> Void)?
    var onDragExit: (() -> Void)?
    private var isDragTarget = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func mouseDown(with event: NSEvent) {
        (superview as? NSButton)?.highlight(true)
    }

    override func mouseUp(with event: NSEvent) {
        (superview as? NSButton)?.highlight(false)
        onOpen?()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isDragTarget = true
        let urls = fileURLs(from: sender)
        if !urls.isEmpty {
            onDragEnter?(urls)
        }
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        leaveDragTarget()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        leaveDragTarget()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(from: sender)
        guard !urls.isEmpty else {
            leaveDragTarget()
            return false
        }
        // No exit here: the drop hint turns into the transfer in place.
        isDragTarget = false
        onFiles?(urls)
        return true
    }

    private func fileURLs(from sender: NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
    }

    private func leaveDragTarget() {
        guard isDragTarget else { return }
        isDragTarget = false
        onDragExit?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isDragTarget else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.45).setFill()
        NSBezierPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            xRadius: 4,
            yRadius: 4
        ).fill()
    }
}
