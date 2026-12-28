import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

final class LinkPreviewCache: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = LinkPreviewCache()

    static let currentSchemaVersion = 2
    static let successTTL: TimeInterval = 7 * 24 * 3600
    static let failureTTL: TimeInterval = 30 * 60
    static let maxDiskEntries = 100
    static let maxHtmlBytes = 256 * 1024
    static let maxImageBytes = 5 * 1024 * 1024
    static let maxIconBytes = 512 * 1024
    static let bannerMaxPixelSize = 720
    static let thumbMaxPixelSize = 180
    static let iconMaxPixelSize = 64
    static let crawlerUserAgent = "facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)"
    static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    let cacheDir: URL
    let queue = DispatchQueue(label: "in.sj010.adbble.linkpreview", qos: .utility)
    let memoryCache = NSCache<NSString, CacheBox>()
    var inFlightURLs: Set<String> = []
    var updateCallbacks: [String: [() -> Void]] = [:]
    var diskEntries: [String: DiskEntry] = [:]
    lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 12
        config.httpMaximumConnectionsPerHost = 2
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    override init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        cacheDir = caches
            .appendingPathComponent("in.sj010.adbble.mac", isDirectory: true)
            .appendingPathComponent("LinkPreviews", isDirectory: true)
        super.init()
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        memoryCache.countLimit = 96
    }

    // MARK: - Public API

    /// Fast RAM lookup safe to call inside SwiftUI `body` on scroll frames.
    /// Never hashes or blocks on disk/queue I/O.
}
