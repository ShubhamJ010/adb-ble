import Foundation

final class PhoneFs {
    var ip: String
    var port: Int
    var token: String
    /// Listing cache shared by WebDAV browsing and agent `files.*` walks.
    /// Repeated semantic searches seconds apart hit this, not the phone.
    let listingCache = FsListingCache()
    /// Re-wakes the Android's sleeping file server; true once it answers again.
    var onWake: (() async -> Bool)?
    /// `retarget` runs on the wake path while a retried request is already
    /// building its URL on a WebDAV queue.
    let endpointLock = NSLock()

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    init(ip: String, port: Int, token: String) {
        self.ip = ip
        self.port = port
        self.token = token
    }

    /// The Android rebinds its ephemeral port every time it wakes from idle sleep.
    static let pruneDirNames: Set<String> = [".trash", ".cache"]
    /// `/sdcard`-relative paths never descended into by default.
    static let prunePaths: Set<String> = ["Android/data", "Android/obb"]
    /// Phone `FsServer` pool is 4 threads; walking wider only queues there.
    static let findConcurrency = 4

}
