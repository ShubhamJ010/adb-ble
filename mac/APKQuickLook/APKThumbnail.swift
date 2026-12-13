import AppKit
import QuickLookThumbnailing

/// Quick Look thumbnail for `.apk` files (extension point
/// `com.apple.quicklook.thumbnail`). Finder uses it as the file's picture, so an
/// APK shows the Android app's own icon instead of a generic document.
@objc(ThumbnailProvider)
final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let metadata = try? ApkMetadata.read(url: request.fileURL)
        let size = request.maximumSize
        let side = min(size.width, size.height)
        let reply = QLThumbnailReply(contextSize: size) { context in
            // Drawn straight into a CGImage: rasterizing a handler-based
            // NSImage in this appex lands the art in one quadrant.
            guard let cgImage = ApkIconRenderer.finderCGImage(for: metadata, size: side) else {
                return false
            }
            // `maximumSize` units do not match the reply context's user
            // space (2× off on Retina), so drawing a `side`-sized square in
            // request units lands the art in one quadrant. Draw into the
            // clip bounds — the actual canvas, in user space.
            let clip = context.boundingBoxOfClipPath
            let canvas = clip.isEmpty ? CGRect(origin: .zero, size: size) : clip
            let sideUser = min(canvas.width, canvas.height)
            let square = CGRect(
                x: canvas.midX - sideUser / 2,
                y: canvas.midY - sideUser / 2,
                width: sideUser,
                height: sideUser
            )
            context.interpolationQuality = .high
            context.draw(cgImage, in: square)
            return true
        }
        handler(reply, nil)
    }
}
