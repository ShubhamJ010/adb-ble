import Foundation
import Network
import UniformTypeIdentifiers

/// File verbs the WebDAV engine needs. `PhoneFs` (Mac→phone mount) and
/// `LocalMacFs` (phone→Mac share) are the two backends; everything above
/// this line (verbs, keep-alive, Range, LOCK) is shared, written once.
final class WebDavServer {
    let backend: any WebDavBackend
    let mountPrefix: String
    let rootDisplayName: String
    /// Non-loopback bind for the Mac share (`nil` = loopback only, ADR-007).
    let bindHost: NWEndpoint.Host?
    let bindHostString: String?
    let preferredPort: UInt16

    /// Config written on the main actor, read on the server queue: locked.
    let configLock = NSLock()
    var _requiredAuth: String?
    var _isReadOnly = false
    var _listingCacheTTL: TimeInterval = 3

    /// Expected `Authorization` header value (`Basic <base64>`), or nil for
    /// no auth. Only the phone→Mac LAN share sets this; Finder mount never.
    var isBlocked: (() -> Bool)?
    /// When true, PUT/DELETE/MKCOL/MOVE get 403.
    var connections: [ObjectIdentifier: NWConnection] = [:]
    let queue = DispatchQueue(label: "in.sj010.adbble.webdav", qos: .userInitiated)
    var listener: NWListener?
    var port: UInt16 = 0
    /// Root collection mtime, fixed at init. A fresh `Date()` per PROPFIND
    /// made polling clients (Material Files) reload in a loop.
    let rootModifiedAt = Date()

    /// Loopback base URL including the share prefix, for HTTP clients
    /// (rclone `:webdav:`) that talk to the server without a Finder mount.
    var idleTimeout: TimeInterval = 30

    /// Fired on every request, so the mount can stay up only while in use.
    var onActivity: (() -> Void)?
    /// Completed transfer speed, in the direction the phone sees it: `download`
    /// means Finder pulled a file, so the phone sent it. Only transfers big and
    /// long enough to describe the link are reported; a 4 KB read never is.
    var onTransferSpeed: ((_ bytesPerSecond: Double, _ download: Bool) -> Void)?
    /// A completed GET or PUT, for the headless sync card. Folder is the parent
    /// folder on the phone. `download` means the phone sent the file, so data
    /// moved phone to Mac. Rate is nil under the same size floor as above.
    var onSyncActivity: ((_ folder: String, _ download: Bool, _ bytes: Int64, _ rate: Double?) -> Void)?
    /// Request trace, so a failed mount says which verb macOS gave up on.
    var onLog: ((String) -> Void)?

    /// Listing/stat cache (`listingCacheTTL`); every write clears it. Finder repeats PROPFIND
    /// for the same folder while scrolling and each miss would be another trip.
    var cache: [String: (expiry: Date, entries: [FsEntry])] = [:]
    let cacheLock = NSLock()
    /// Protects `uploads`, `idleGenerations`, and `ephemeralFiles` across
    /// `queue`, `MainActor`, and the Swift Concurrency pool.
    let stateLock = NSLock()
    /// In-memory store for macOS AppleDouble (`._*`) and `.DS_Store` files so
    /// Finder `copyfile(3)` succeeds without polluting `/sdcard`.
    var ephemeralFiles: [String: (data: Data, modified: Date)] = [:]
    var ephemeralBytes = 0
    static let maxEphemeralFiles = 256
    static let maxEphemeralFileBytes = 512 * 1024
    static let maxEphemeralTotalBytes = 4 * 1024 * 1024
    /// A live upload is only referenced by its own receive callbacks, so the
    /// server has to hold it until the body has been stored.
    var uploads: [ObjectIdentifier: Upload] = [:]
    /// Bumped per connection: a pending idle close only fires when the count
    /// still matches, so any new request cancels it.
    var idleGenerations: [ObjectIdentifier: Int] = [:]

    init(fs: PhoneFs, shareName: String? = nil) {
        self.backend = fs
        self.bindHost = nil
        self.bindHostString = nil
        self.preferredPort = 0
        let trimmed = (shareName ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        self.mountPrefix = trimmed.isEmpty ? "" : "/\(trimmed)"
        self.rootDisplayName = trimmed.isEmpty ? "sdcard" : trimmed
    }

    /// Phone→Mac share: LAN bind, fixed preferred port, root named for UI.
    init(backend: any WebDavBackend, bindIP: String, preferredPort: UInt16, rootName: String) {
        self.backend = backend
        self.bindHost = IPv4Address(bindIP).map { NWEndpoint.Host.ipv4($0) } ?? .ipv4(.loopback)
        self.bindHostString = bindIP
        self.preferredPort = preferredPort
        let trimmed = rootName.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        self.mountPrefix = ""
        self.rootDisplayName = trimmed.isEmpty ? "Mac" : trimmed
    }

    // MARK: - Lifecycle

    /// A transfer only describes the link if it moved enough bytes over enough
    /// time; a 4 KB read is per-request overhead, not throughput.
    let activityLock = NSLock()
    var lastActivityNote = Date.distantPast

    /// Throttled `onActivity` for mid-transfer chunks: a single file running
    /// >30 min must not look idle to the mount TTL just because no new
    /// request head arrived.
    static let mutatingMethods: Set<String> = ["PUT", "DELETE", "MKCOL", "MOVE"]

    /// LAN share gates (nil/false on the Finder mount path): auth first, so an
    /// unauthenticated OPTIONS probe learns 401 + realm, not 200.
    static let xmlType = "application/xml; charset=utf-8"

    static let davHeaders = [
        "DAV": "1, 2",
        "Allow": "OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, PROPPATCH, MKCOL, MOVE, LOCK, UNLOCK",
        "MS-Author-Via": "DAV",
        "Accept-Ranges": "bytes",
    ]

    static let emptyPropPatch = """
    <?xml version="1.0" encoding="utf-8"?>
    <D:multistatus xmlns:D="DAV:"><D:response><D:href>/</D:href>
    <D:propstat><D:prop/><D:status>HTTP/1.1 403 Forbidden</D:status></D:propstat>
    </D:response></D:multistatus>
    """

    static let httpDateFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

}
