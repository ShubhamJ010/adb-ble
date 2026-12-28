import AppKit
import Foundation

/// Persistent on-disk cache for Android app icons, contact photos, and notification
/// BigPicture images. Stores icons in `~/Library/Caches/in.sj010.adbble.mac/AppIcons/`
/// with versionCode invalidation and 30-day eviction.
final class IconCache {
    static let shared = IconCache()

    let appIconsDir: URL
    let spotlightIconsDir: URL
    let contactPhotosDir: URL
    let notifImagesDir: URL
    let albumArtDir: URL
    let manifestURL: URL
    let queue = DispatchQueue(label: "in.sj010.adbble.iconcache", qos: .utility)
    var manifest: [String: ManifestEntry] = [:]
    /// Coalesces concurrent fetches of the same path (all state guarded by `queue`).
    var inFlightFetches: [String: Task<Data?, Never>] = [:]
    var nsImageCache: [String: NSImage] = [:]
    var marbleIconCache: [String: MarbleIconData] = [:]
    /// Fired on the main queue whenever an app icon PNG is stored (single or sprite batch).
    var onAppIconStored: ((String) -> Void)?
    /// Decoded contact photos / notification images, so SwiftUI row bodies do not
    /// re-read PNGs from disk on every render pass.
    let imageMemoryCache = NSCache<NSString, NSImage>()

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let root = caches.appendingPathComponent("in.sj010.adbble.mac", isDirectory: true)
        appIconsDir = root.appendingPathComponent("AppIcons", isDirectory: true)
        spotlightIconsDir = root.appendingPathComponent("SpotlightIcons", isDirectory: true)
        contactPhotosDir = root.appendingPathComponent("ContactPhotos", isDirectory: true)
        notifImagesDir = root.appendingPathComponent("NotifImages", isDirectory: true)
        albumArtDir = root.appendingPathComponent("AlbumArt", isDirectory: true)
        manifestURL = appIconsDir.appendingPathComponent("manifest.json")

        try? FileManager.default.createDirectory(at: appIconsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: spotlightIconsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: contactPhotosDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: notifImagesDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: albumArtDir, withIntermediateDirectories: true)
        imageMemoryCache.countLimit = 256
        loadManifest()
    }

}
