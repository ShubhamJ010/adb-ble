import Foundation
import Network
import UniformTypeIdentifiers

/// File verbs the WebDAV engine needs. `PhoneFs` (Mac→phone mount) and
/// `LocalMacFs` (phone→Mac share) are the two backends; everything above
/// this line (verbs, keep-alive, Range, LOCK) is shared, written once.
protocol WebDavBackend: AnyObject {
    func list(_ path: String) async throws -> [FsEntry]
    func stream(_ path: String, offset: Int64, length: Int64) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse)
    func write(_ path: String, fromFile file: URL) async throws
    func delete(_ path: String) async throws
    func makeCollection(_ path: String) async throws
    func move(_ from: String, to: String) async throws
}

extension PhoneFs: WebDavBackend {
    // Witnesses pin the unlabeled/defaulted variants to protocol shape.
    // WebDavServer owns its own short listingCacheTTL, so bypass PhoneFs's 5 min cache.
    func list(_ path: String) async throws -> [FsEntry] {
        try await list(path, useCache: false)
    }

    func write(_ path: String, fromFile file: URL) async throws {
        try await write(path, fromFile: file, share: false, resumeFrom: 0, onProgress: nil)
    }
}

/// Loopback WebDAV server that turns Finder and Terminal into calls on the
/// phone's `/fs/*` API (ADR-007). No kext, no extension, no extra process.
///
/// Connections stay open between requests: WebDAVFS creates a file with one PUT
/// and then sends the bytes on the same socket, so closing after every response
/// kills the upload mid-body. Sockets that go quiet for `idleTimeout` are closed
/// instead of pooling forever. The phone side is one request per connection.
final class WebDavServer {
    private let backend: any WebDavBackend
    private let mountPrefix: String
    private let rootDisplayName: String
    /// Non-loopback bind for the Mac share (`nil` = loopback only, ADR-007).
    private let bindHost: NWEndpoint.Host?
    private let bindHostString: String?
    private let preferredPort: UInt16

    /// Config written on the main actor, read on the server queue: locked.
    private let configLock = NSLock()
    private var _requiredAuth: String?
    private var _isReadOnly = false
    private var _listingCacheTTL: TimeInterval = 3

    /// Expected `Authorization` header value (`Basic <base64>`), or nil for
    /// no auth. Only the phone→Mac LAN share sets this; Finder mount never.
    var requiredAuth: String? {
        get { configLock.lock(); defer { configLock.unlock() }; return _requiredAuth }
        set { configLock.lock(); _requiredAuth = newValue; configLock.unlock() }
    }
    /// When true, every request gets 403 (Mac screen locked gate).
    /// Set once before start; the closure itself reads locked state.
    var isBlocked: (() -> Bool)?
    /// When true, PUT/DELETE/MKCOL/MOVE get 403.
    var isReadOnly: Bool {
        get { configLock.lock(); defer { configLock.unlock() }; return _isReadOnly }
        set { configLock.lock(); _isReadOnly = newValue; configLock.unlock() }
    }
    /// Listing/stat cache lifetime. Finder mount: 3s. Phone→Mac share: 15s
    /// while phone screen open, so polling revalidates at most every 15s.
    var listingCacheTTL: TimeInterval {
        get { configLock.lock(); defer { configLock.unlock() }; return _listingCacheTTL }
        set { configLock.lock(); _listingCacheTTL = newValue; configLock.unlock() }
    }
    /// Live client sockets, cancelled wholesale by stop().
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let queue = DispatchQueue(label: "in.sj010.adbble.webdav", qos: .userInitiated)
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    /// Root collection mtime, fixed at init. A fresh `Date()` per PROPFIND
    /// made polling clients (Material Files) reload in a loop.
    private let rootModifiedAt = Date()

    /// Loopback base URL including the share prefix, for HTTP clients
    /// (rclone `:webdav:`) that talk to the server without a Finder mount.
    var loopbackURL: String? { urlString(host: "127.0.0.1") }

    /// URL on the bound LAN host (phone→Mac share). Falls back to loopback.
    var publicURL: String? { urlString(host: bindHostString ?? "127.0.0.1") }

    private func urlString(host: String) -> String? {
        guard port > 0 else { return nil }
        let prefix = mountPrefix.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? mountPrefix
        return "http://\(host):\(port)\(prefix)/"
    }

    /// How long a socket waits for its next request. WebDAVFS pools sockets, so
    /// without this a finished mount would leak descriptors for the app's life.
    /// A request in flight is never interrupted: the clock only runs between one
    /// response and the next request head.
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
    private var cache: [String: (expiry: Date, entries: [FsEntry])] = [:]
    private let cacheLock = NSLock()
    /// Protects `uploads`, `idleGenerations`, and `ephemeralFiles` across
    /// `queue`, `MainActor`, and the Swift Concurrency pool.
    private let stateLock = NSLock()
    /// In-memory store for macOS AppleDouble (`._*`) and `.DS_Store` files so
    /// Finder `copyfile(3)` succeeds without polluting `/sdcard`.
    private var ephemeralFiles: [String: (data: Data, modified: Date)] = [:]
    private var ephemeralBytes = 0
    private static let maxEphemeralFiles = 256
    private static let maxEphemeralFileBytes = 512 * 1024
    private static let maxEphemeralTotalBytes = 4 * 1024 * 1024
    /// A live upload is only referenced by its own receive callbacks, so the
    /// server has to hold it until the body has been stored.
    private var uploads: [ObjectIdentifier: Upload] = [:]
    /// Bumped per connection: a pending idle close only fires when the count
    /// still matches, so any new request cancels it.
    private var idleGenerations: [ObjectIdentifier: Int] = [:]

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
    static func transferRate(bytes: Int64, seconds: TimeInterval) -> Double? {
        guard bytes >= 512 * 1024, seconds >= 0.05 else { return nil }
        return Double(bytes) / seconds
    }

    private let activityLock = NSLock()
    private var lastActivityNote = Date.distantPast

    /// Throttled `onActivity` for mid-transfer chunks: a single file running
    /// >30 min must not look idle to the mount TTL just because no new
    /// request head arrived.
    func noteActivity() {
        activityLock.lock()
        let now = Date()
        guard now.timeIntervalSince(lastActivityNote) >= 30 else {
            activityLock.unlock()
            return
        }
        lastActivityNote = now
        activityLock.unlock()
        onActivity?()
    }

    private func reportTransfer(bytes: Int64, since start: Date, download: Bool) -> Double? {
        guard let rate = Self.transferRate(bytes: bytes, seconds: Date().timeIntervalSince(start)) else { return nil }
        onTransferSpeed?(rate, download)
        return rate
    }

    /// Exact match first, then case-insensitive. Android storage answers any
    /// case, so a lowercase WebDAV path must still resolve to the real entry.
    static func matchEntry(name: String, in entries: [FsEntry]) -> FsEntry? {
        entries.first { $0.name == name }
            ?? entries.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Parent folder of a transferred file path. Root files report `/`.
    static func syncFolder(_ path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    func start() throws {
        guard listener == nil else { return }
        // Preferred port first (stable phone bookmark), ephemeral fallback.
        var attempts: [NWEndpoint.Port] = []
        if preferredPort > 0, let preferred = NWEndpoint.Port(rawValue: preferredPort) {
            attempts.append(preferred)
        }
        attempts.append(.any)
        for attempt in attempts {
            if let started = try? tryStart(port: attempt) {
                listener = started.listener
                port = started.port
                onLog?("dav listening · \(bindHostString ?? "127.0.0.1"):\(started.port)")
                return
            }
        }
        throw FsError.unreachable("WebDAV listener did not start")
    }

    private func tryStart(port: NWEndpoint.Port) throws -> (listener: NWListener, port: UInt16)? {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: bindHost ?? .ipv4(.loopback), port: port)
        let listener = try NWListener(using: parameters)

        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        // A failed listener still has a port. Returning its URL would hand
        // rclone a dead loopback port, so only a ready listener may pass.
        guard ready.wait(timeout: .now() + 3) != .timedOut,
              case .ready = listener.state,
              let rawPort = listener.port?.rawValue, rawPort > 0
        else {
            listener.cancel()
            return nil
        }
        return (listener, rawPort)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
        stateLock.lock()
        idleGenerations.removeAll()
        uploads.removeAll()
        ephemeralFiles.removeAll()
        ephemeralBytes = 0
        let live = Array(connections.values)
        connections.removeAll()
        stateLock.unlock()
        // Keep-alive sockets outlive the listener otherwise: clients could
        // keep browsing after toggle-off, sleep, or BLE drop.
        live.forEach { $0.cancel() }
        invalidateCache()
    }

    private func registerUpload(_ upload: Upload) {
        stateLock.lock()
        uploads[ObjectIdentifier(upload)] = upload
        stateLock.unlock()
    }

    private func retire(_ upload: Upload) {
        stateLock.lock()
        uploads.removeValue(forKey: ObjectIdentifier(upload))
        stateLock.unlock()
    }

    // MARK: - Idle sockets

    private func armIdleClose(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        stateLock.lock()
        let generation = (idleGenerations[key] ?? 0) + 1
        idleGenerations[key] = generation
        stateLock.unlock()
        queue.asyncAfter(deadline: .now() + idleTimeout) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let expired = self.idleGenerations[key] == generation
            if expired {
                self.idleGenerations.removeValue(forKey: key)
            }
            self.stateLock.unlock()
            guard expired else { return }
            self.onLog?("dav idle close")
            connection.cancel()
        }
    }

    private func disarmIdleClose(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        stateLock.lock()
        if let generation = idleGenerations[key] {
            idleGenerations[key] = generation + 1
        }
        stateLock.unlock()
    }

    private func forgetConnection(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        stateLock.lock()
        idleGenerations.removeValue(forKey: key)
        connections.removeValue(forKey: key)
        stateLock.unlock()
    }

    /// Terminal for a socket whose request can no longer be served: a body may
    /// still be unread, so it is never handed back to the keep-alive loop.
    private func drop(_ connection: NWConnection) {
        forgetConnection(connection)
        connection.cancel()
    }

    private func invalidateCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheLock.unlock()
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        stateLock.lock()
        connections[ObjectIdentifier(connection)] = connection
        stateLock.unlock()
        connection.start(queue: queue)
        readHead(connection, buffer: Data())
    }

    private func readHead(_ connection: NWConnection, buffer: Data) {
        armIdleClose(connection)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffered = buffer
            if let data { buffered.append(data) }
            if let end = buffered.range(of: Data("\r\n\r\n".utf8)) {
                let head = Data(buffered[..<end.lowerBound])
                let rest = Data(buffered[end.upperBound...])
                self.handleHead(connection, head: head, bodyPrefix: rest)
                return
            }
            if error != nil || isComplete || buffered.count > 128 * 1024 {
                self.drop(connection)
                return
            }
            self.readHead(connection, buffer: buffered)
        }
    }

    private func handleHead(_ connection: NWConnection, head: Data, bodyPrefix: Data) {
        disarmIdleClose(connection)
        guard let text = String(data: head, encoding: .utf8),
              let requestLine = text.components(separatedBy: "\r\n").first
        else {
            drop(connection)
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        let requestParts = requestLine.split(separator: " ")
        guard requestParts.count >= 2 else {
            drop(connection)
            return
        }
        let method = String(requestParts[0]).uppercased()
        let decodedPath = Self.decodePath(String(requestParts[1]))

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        if let gate = gateStatus(method: method, headers: headers) {
            respond(connection, status: gate.status, headers: gate.headers,
                    closeAfterSend: method == "PUT")
            return
        }

        if method == "OPTIONS", decodedPath == "/" {
            respond(connection, status: 200, headers: Self.davHeaders)
            return
        }
        guard let path = stripPrefix(decodedPath) else {
            respond(connection, status: 404)
            return
        }
        onActivity?()
        onLog?("dav \(method) \(path)")

        if method == "PUT" {
            if let blockedStatus = Self.blockedSystemPath(path) {
                respond(connection, status: blockedStatus, closeAfterSend: true)
                return
            }
            // webdavfs streams writes: it may wait for an interim 100 before the
            // body, and it may send chunked framing instead of Content-Length.
            if (headers["expect"] ?? "").lowercased().contains("100-continue") {
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                                completion: .contentProcessed { _ in })
            }
            let chunked = (headers["transfer-encoding"] ?? "").lowercased().contains("chunked")
            // webdavfs first creates the file with Content-Length: 0 and only then
            // writes the bytes (large bodies arrive with no framing at all, ended
            // by a half-close), so all three shapes have to be understood.
            let framing: UploadFraming
            if chunked {
                framing = .chunked
            } else if let declared = headers["content-length"], let length = Int64(declared) {
                framing = .fixed(length)
            } else {
                framing = .untilClose
            }
            onLog?("dav PUT \(path) · \(framing) · " + headers.map { "\($0)=\($1)" }.sorted().joined(separator: " "))
            let upload = Upload(server: self, connection: connection, path: path, framing: framing)
            registerUpload(upload)
            upload.feed(bodyPrefix)
            return
        }
        Task { await self.route(method: method, path: path, headers: headers, connection: connection) }
    }

    private func route(method: String, path: String, headers: [String: String], connection: NWConnection) async {
        do {
            if let blocked = Self.blockedSystemPath(path) {
                respond(connection, status: blocked,
                        headers: blocked == 200 ? ["Content-Type": "text/plain"] : [:])
                return
            }
            if Self.isEphemeralMeta(path) {
                handleEphemeral(method: method, path: path, headers: headers, connection: connection)
                return
            }
            switch method {
            case "OPTIONS":
                respond(connection, status: 200, headers: Self.davHeaders)
            case "PROPFIND":
                try await propfind(path: path, depth: Int(headers["depth"] ?? "1") ?? 1, connection: connection)
            case "GET", "HEAD":
                try await get(path: path, headers: headers, head: method == "HEAD", connection: connection)
            case "DELETE":
                try await backend.delete(path)
                invalidateCache()
                respond(connection, status: 204)
            case "MKCOL":
                try await backend.makeCollection(path)
                invalidateCache()
                respond(connection, status: 201)
            case "MOVE":
                guard let targetPath = destinationPath(headers) else {
                    respond(connection, status: 400)
                    return
                }
                try await backend.move(path, to: targetPath)
                invalidateCache()
                respond(connection, status: 201)
            case "LOCK":
                respondLock(path: path, connection: connection)
            case "UNLOCK":
                respond(connection, status: 204)
            case "PROPPATCH":
                respondPropPatch(connection)
            default:
                respond(connection, status: 405)
            }
        } catch {
            respond(connection, status: Self.httpStatus(for: error), headers: ["Content-Type": "text/plain"],
                    body: Data("\(error.localizedDescription)\n".utf8))
        }
    }

    private static let mutatingMethods: Set<String> = ["PUT", "DELETE", "MKCOL", "MOVE"]

    /// LAN share gates (nil/false on the Finder mount path): auth first, so an
    /// unauthenticated OPTIONS probe learns 401 + realm, not 200.
    private func gateStatus(method: String, headers: [String: String])
        -> (status: Int, headers: [String: String])? {
        if let requiredAuth, headers["authorization"] != requiredAuth {
            return (401, ["WWW-Authenticate": "Basic realm=\"AdbBle\""])
        }
        if isBlocked?() == true { return (403, [:]) }
        if isReadOnly, Self.mutatingMethods.contains(method) { return (403, [:]) }
        return nil
    }

    private static func httpStatus(for error: Error) -> Int {
        switch error as? FsError {
        case .needsPermission: return 403
        case .failed(let code) where (400..<600).contains(code): return code
        default: return 500
        }
    }

    // MARK: - WebDAV verbs

    private func propfind(path: String, depth: Int, connection: NWConnection) async throws {
        let self_ = try await stat(path)
        let parent = (path as NSString).deletingLastPathComponent
        let selfHref = Self.href(
            prefix: mountPrefix,
            path: path == "/" ? "/" : (parent.isEmpty ? "/" : parent),
            name: path == "/" ? nil : self_.name,
            isDirectory: self_.isDirectory
        )
        var results = [Self.responseXML(
            href: selfHref,
            entry: self_
        )]
        if depth > 0, self_.isDirectory {
            for child in try await list(path) {
                results.append(Self.responseXML(
                    href: Self.href(prefix: mountPrefix, path: path, name: child.name, isDirectory: child.isDirectory),
                    entry: child
                ))
            }
        }
        respond(connection, status: 207, headers: ["Content-Type": Self.xmlType],
                body: Self.multistatus(results.joined()))
    }

    /// webdavfs locks a file before its first write and treats a reply without
    /// <D:locktoken> as someone else's lock (EPERM on write).
    private func respondLock(path: String, connection: NWConnection) {
        let token = "opaquelocktoken:\(UUID().uuidString)"
        let href = Self.href(prefix: mountPrefix, path: path, name: nil, isDirectory: false)
        respond(connection, status: 200,
                headers: ["Lock-Token": "<\(token)>", "Content-Type": Self.xmlType],
                body: Data(Self.lockXML(href: href, token: token).utf8))
    }

    private func respondPropPatch(_ connection: NWConnection) {
        respond(connection, status: 207, headers: ["Content-Type": "application/xml"],
                body: Data(Self.emptyPropPatch.utf8))
    }

    /// MOVE destination header as a path this mount owns, or nil.
    /// Extracts the path directly when `Destination` contains raw spaces,
    /// `#`, `%`, or Unicode so `URL(string:)` never drops or truncates it.
    func destinationPath(_ headers: [String: String]) -> String? {
        guard let destination = headers["destination"]?.trimmingCharacters(in: .whitespaces),
              !destination.isEmpty else { return nil }
        let rawPath: String
        if let schemeRange = destination.range(of: "://") {
            let afterScheme = destination[schemeRange.upperBound...]
            guard let slash = afterScheme.firstIndex(of: "/") else { return nil }
            rawPath = String(afterScheme[slash...])
        } else {
            rawPath = destination
        }
        return stripPrefix(Self.decodePath(rawPath))
    }

    private static let xmlType = "application/xml; charset=utf-8"

    private static func multistatus(_ responses: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
        \(responses)</D:multistatus>
        """.utf8)
    }

    private func get(path: String, headers: [String: String], head: Bool, connection: NWConnection) async throws {
        let entry = try await stat(path)
        guard !entry.isDirectory else {
            respond(connection, status: 405)
            return
        }
        var offset: Int64 = 0
        var length = entry.size
        var status = 200
        var extra = [
            "Content-Type": Self.mime(entry.name),
            "Accept-Ranges": "bytes",
            "ETag": Self.etag(entry),
        ]
        if let requested = headers["range"], let range = Self.parseRange(requested, size: entry.size) {
            offset = range.lowerBound
            length = range.upperBound - range.lowerBound + 1
            status = 206
            extra["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound)/\(entry.size)"
        }
        if head || length == 0 {
            if head { extra["Content-Length"] = String(length) }
            respond(connection, status: status, headers: extra)
            return
        }

        // Start before the stream request so a short ranged read includes its
        // setup instead of reporting a near-instant, inflated peak.
        let started = Date()
        let (chunks, response) = try await backend.stream(path, offset: offset, length: length)
        guard response.statusCode == 200 || response.statusCode == 206 else {
            throw FsError.failed(response.statusCode)
        }
        guard await sendHead(connection, status: status, headers: extra, length: length) else {
            drop(connection)
            return
        }
        var received: Int64 = 0
        do {
            for try await chunk in chunks {
                guard !chunk.isEmpty else { continue }
                guard await send(connection, chunk) else {
                    drop(connection)
                    return
                }
                received += Int64(chunk.count)
                noteActivity()
            }
        } catch {
            drop(connection)
            return
        }
        let rate = reportTransfer(bytes: received, since: started, download: true)
        // Ranged/resumed reads (offset > 0) excluded: counting them would
        // double-count bytes a full GET already reported.
        if offset == 0 {
            onSyncActivity?(Self.syncFolder(path), true, received, rate)
        }
        readHead(connection, buffer: Data())
    }

    private func handleEphemeral(method: String, path: String, headers: [String: String], connection: NWConnection) {
        switch method {
        case "PROPFIND":
            guard let item = getEphemeral(path) else {
                respond(connection, status: 404)
                return
            }
            let entry = FsEntry(
                name: (path as NSString).lastPathComponent,
                isDirectory: false,
                size: Int64(item.data.count),
                modified: item.modified
            )
            let href = Self.href(prefix: mountPrefix, path: path, name: nil, isDirectory: false)
            respond(connection, status: 207, headers: ["Content-Type": Self.xmlType],
                    body: Self.multistatus(Self.responseXML(href: href, entry: entry)))
        case "GET", "HEAD":
            guard let item = getEphemeral(path) else {
                respond(connection, status: 404)
                return
            }
            var body = item.data
            var status = 200
            var extra = ["Content-Type": "application/octet-stream", "Accept-Ranges": "bytes"]
            if let requested = headers["range"], let range = Self.parseRange(requested, size: Int64(body.count)) {
                let lo = Int(range.lowerBound)
                let hi = Int(range.upperBound)
                body = Data(body[lo...hi])
                status = 206
                extra["Content-Range"] = "bytes \(lo)-\(hi)/\(item.data.count)"
            }
            if method == "HEAD" {
                extra["Content-Length"] = String(body.count)
                respond(connection, status: status, headers: extra)
            } else {
                respond(connection, status: status, headers: extra, body: body)
            }
        case "DELETE":
            respond(connection, status: removeEphemeral(path) ? 204 : 404)
        case "LOCK":
            respondLock(path: path, connection: connection)
        case "UNLOCK":
            respond(connection, status: 204)
        case "PROPPATCH":
            respondPropPatch(connection)
        case "MOVE":
            guard let targetPath = destinationPath(headers),
                  let existing = getEphemeral(path)
            else {
                respond(connection, status: 404)
                return
            }
            if Self.isEphemeralMeta(targetPath) {
                _ = setEphemeral(targetPath, data: existing.data)
            }
            _ = removeEphemeral(path)
            respond(connection, status: 201)
        default:
            respond(connection, status: 404)
        }
    }

    private func getEphemeral(_ path: String) -> (data: Data, modified: Date)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return ephemeralFiles[path]
    }

    private func setEphemeral(_ path: String, data: Data) -> Bool {
        guard data.count <= Self.maxEphemeralFileBytes else { return false }
        stateLock.lock()
        defer { stateLock.unlock() }
        if let existing = ephemeralFiles.removeValue(forKey: path) {
            ephemeralBytes -= existing.data.count
        }
        while (ephemeralFiles.count >= Self.maxEphemeralFiles
                || ephemeralBytes + data.count > Self.maxEphemeralTotalBytes),
              let victim = ephemeralFiles.min(by: { $0.value.modified < $1.value.modified })?.key,
              let removed = ephemeralFiles.removeValue(forKey: victim) {
            ephemeralBytes -= removed.data.count
        }
        ephemeralFiles[path] = (data, Date())
        ephemeralBytes += data.count
        return true
    }

    private func removeEphemeral(_ path: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let removed = ephemeralFiles.removeValue(forKey: path) else { return false }
        ephemeralBytes -= removed.data.count
        return true
    }

    // MARK: - Listings

    private func list(_ path: String) async throws -> [FsEntry] {
        if let hit = cachedEntries(path) { return hit }
        let entries = try await backend.list(path)
        storeEntries(path, entries)
        return entries
    }

    // Locking stays in synchronous helpers: `NSLock.lock` is banned in async code.
    private func cachedEntries(_ path: String) -> [FsEntry]? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let hit = cache[path], hit.expiry > Date() else { return nil }
        return hit.entries
    }

    private func storeEntries(_ path: String, _ entries: [FsEntry]) {
        cacheLock.lock()
        cache[path] = (Date().addingTimeInterval(listingCacheTTL), entries)
        cacheLock.unlock()
    }

    private func stat(_ path: String) async throws -> FsEntry {
        if path == "/" {
            return FsEntry(name: rootDisplayName, isDirectory: true, size: 0, modified: rootModifiedAt)
        }
        let name = (path as NSString).lastPathComponent
        let parent = (path as NSString).deletingLastPathComponent
        let entries = try await list(parent.isEmpty ? "/" : parent)
        guard let entry = Self.matchEntry(name: name, in: entries) else {
            throw FsError.failed(404)
        }
        return entry
    }

    // MARK: - PUT sink

    private enum UploadFraming: CustomStringConvertible {
        case fixed(Int64)
        case chunked
        case untilClose

        var description: String {
            switch self {
            case .fixed(let length): return "len=\(length)"
            case .chunked: return "chunked"
            case .untilClose: return "until-close"
            }
        }

        /// Declared body size, nil when the framing does not state one.
        var declaredLength: Int64? {
            if case .fixed(let length) = self { return length }
            return nil
        }
    }

    /// Streams a PUT body to a temp file, then hands it to the phone.
    /// Handles both fixed-length and chunked framing without buffering the file.
    private final class Upload {
        private let server: WebDavServer
        private let connection: NWConnection
        private let path: String
        private let file: URL
        private let handle: FileHandle
        private let framing: UploadFraming
        private var remaining: Int64
        private var buffer = Data()

        private var chunked: Bool {
            if case .chunked = framing { return true }
            return false
        }

        private var chunkRemaining: Int?
        private var finished = false

        init(server: WebDavServer, connection: NWConnection, path: String, framing: UploadFraming) {
            self.server = server
            self.connection = connection
            self.path = path
            self.framing = framing
            self.remaining = framing.declaredLength ?? 0
            file = FileManager.default.temporaryDirectory
                .appendingPathComponent("adbble-put-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: file.path, contents: nil)
            handle = (try? FileHandle(forWritingTo: file)) ?? FileHandle.nullDevice
        }

        /// A stopped server or cancelled socket drops the last reference to an
        /// upload mid-body. Without this the file handle and the partial temp
        /// file outlive the mount.
        deinit {
            try? handle.close()
            if !finished {
                try? FileManager.default.removeItem(at: file)
            }
        }

        /// Seeds the upload with bytes that arrived alongside the head.
        func feed(_ data: Data) {
            guard !finished else { return }
            if !data.isEmpty { buffer.append(data) }
            drain()
            guard !finished else { return }
            if case .fixed = framing, remaining <= 0 { finish(); return }
            pump()
        }

        /// Consumes whole frames from `buffer`, leaving a partial frame for later.
        private func drain() {
            while !finished {
                if let size = chunkRemaining {
                    let take = min(size, buffer.count)
                    consume(take)
                    let left = size - take
                    chunkRemaining = left
                    if left > 0 { return }
                    // Chunk data is followed by CRLF.
                    if buffer.count < 2 { chunkRemaining = 0; return }
                    buffer.removeFirst(2)
                    chunkRemaining = nil
                    continue
                }

                if chunked {
                    guard let lineEnd = buffer.range(of: Data("\r\n".utf8)) else { return }
                    let line = String(decoding: buffer[..<lineEnd.lowerBound], as: UTF8.self)
                    buffer.removeSubrange(..<lineEnd.upperBound)
                    let hex = (line.split(separator: ";").first.map(String.init) ?? "")
                        .trimmingCharacters(in: .whitespaces)
                    guard let size = Int(hex, radix: 16), size >= 0 else {
                        abort()
                        return
                    }
                    if size == 0 {
                        finish()
                        return
                    }
                    chunkRemaining = size
                    continue
                }

                // Frames without a length (`untilClose`) are all body, so drain
                // everything; otherwise count down the declared length. Either way
                // the buffer is emptied per callback, never grown to file size.
                if case .untilClose = framing {
                    if !buffer.isEmpty {
                        write(buffer)
                        buffer.removeAll(keepingCapacity: true)
                    }
                    return
                }
                let take = min(Int(remaining), buffer.count)
                consume(take)
                remaining -= Int64(take)
                return
            }
        }

        /// Writes the head of `buffer`. Whole-buffer is the norm; only the final
        /// partial frame needs a slice, so the steady state copies nothing.
        private func consume(_ count: Int) {
            guard count > 0 else { return }
            if count >= buffer.count {
                write(buffer)
                buffer.removeAll(keepingCapacity: true)
            } else {
                write(Data(buffer.prefix(count)))
                buffer.removeFirst(count)
            }
        }

        /// Exactly one receive is in flight at a time; arming a second one on the
        /// same connection makes Network.framework stall the stream mid-body.
        private func pump() {
            guard !finished else { return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                // Network.framework hands each chunk over as a bridged object; in a
                // tight receive loop without a pool they pile up until the queue's
                // pool drains, which costs a whole body's worth of resident memory.
                autoreleasepool {
                    if let data, !data.isEmpty {
                        self.buffer.append(data)
                        self.drain()
                    }
                    if self.finished { return }
                    if case .fixed = self.framing, self.remaining <= 0 { self.finish(); return }
                    if error != nil { self.abort(); return }
                    if isComplete {
                        // EOF ends a body that was sent without any framing at all.
                        if case .untilClose = self.framing { self.finish() } else { self.abort() }
                        return
                    }
                    self.pump()
                }
            }
        }

        /// Raw `write(2)`: `FileHandle.write(contentsOf:)` keeps the backing store
        /// of every slice it is handed, so streaming a body through it costs a
        /// body's worth of resident memory (128 MB file -> +128 MB RSS). Writing
        /// straight to the descriptor holds only the receive buffer.
        private func write(_ data: Data) {
            guard !data.isEmpty else { return }
            let descriptor = handle.fileDescriptor
            var failed = false
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let count = Darwin.write(descriptor, base.advanced(by: offset), raw.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    if count <= 0 {
                        failed = true
                        break
                    }
                    offset += count
                }
            }
            if failed {
                abort(status: 500)
                return
            }
            server.noteActivity()
        }

        private func finish() {
            guard !finished else { return }
            finished = true
            server.retire(self)
            try? handle.close()
            let connection = self.connection
            let path = self.path
            let file = self.file
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
            if WebDavServer.isEphemeralMeta(path) {
                let data = (try? Data(contentsOf: file)) ?? Data()
                try? FileManager.default.removeItem(at: file)
                let stored = server.setEphemeral(path, data: data)
                server.respond(connection, status: stored ? 201 : 413)
                return
            }
            Task {
                do {
                    let started = Date()
                    try await server.backend.write(path, fromFile: file)
                    // Finder hands the body over the loopback socket, so only the
                    // phone write can describe the Wi-Fi link.
                    let rate = server.reportTransfer(bytes: size, since: started, download: false)
                    server.onSyncActivity?(WebDavServer.syncFolder(path), false, size, rate)
                    server.invalidateCache()
                    server.onLog?("dav PUT \(path) stored \(size) bytes")
                    server.respond(connection, status: 201)
                } catch {
                    server.onLog?("dav PUT \(path) failed after \(size) bytes: \(error)")
                    server.respond(connection, status: WebDavServer.httpStatus(for: error))
                }
                try? FileManager.default.removeItem(at: file)
            }
        }

        private func abort(status: Int = 400) {
            guard !finished else { return }
            finished = true
            server.retire(self)
            server.onLog?("dav PUT \(path) aborted at \(buffer.count) buffered bytes")
            try? handle.close()
            try? FileManager.default.removeItem(at: file)
            server.respond(connection, status: status, closeAfterSend: true)
        }
    }

    // MARK: - Responses

    private func respond(_ connection: NWConnection, status: Int, headers: [String: String] = [:], body: Data = Data(), closeAfterSend: Bool = false) {
        var merged = headers
        if merged["Content-Length"] == nil {
            merged["Content-Length"] = String(body.count)
        }
        if closeAfterSend {
            merged["Connection"] = "close"
        }
        var data = Data(Self.headString(status: status, headers: merged, length: nil).utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil || closeAfterSend {
                // Rejected PUT: body bytes remain unread. Closing stops them
                // being parsed as the next request on a keep-alive socket.
                self.forgetConnection(connection)
                connection.cancel()
                return
            }
            self.readHead(connection, buffer: Data())
        })
    }

    private func sendHead(_ connection: NWConnection, status: Int, headers: [String: String], length: Int64) async -> Bool {
        await send(connection, Data(Self.headString(status: status, headers: headers, length: length).utf8))
    }

    private func send(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private static func headString(status: Int, headers: [String: String], length: Int64?) -> String {
        var lines = "HTTP/1.1 \(status) \(reason(status))\r\n"
        var all = headers
        if let length { all["Content-Length"] = String(length) }
        if all["Connection"] == nil { all["Connection"] = "keep-alive" }
        all["Server"] = "AdbBle"
        all["Date"] = httpDate(Date())
        for (name, value) in all {
            lines += "\(name): \(value)\r\n"
        }
        return lines + "\r\n"
    }

    // MARK: - Formatting

    private static let davHeaders = [
        "DAV": "1, 2",
        "Allow": "OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, PROPPATCH, MKCOL, MOVE, LOCK, UNLOCK",
        "MS-Author-Via": "DAV",
        "Accept-Ranges": "bytes",
    ]

    private static func lockXML(href: String, token: String) -> String {
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <D:prop xmlns:D="DAV:"><D:lockdiscovery><D:activelock>
        <D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope>
        <D:depth>infinity</D:depth><D:owner><D:href>AdbBle</D:href></D:owner>
        <D:timeout>Second-3600</D:timeout>
        <D:locktoken><D:href>\(token)</D:href></D:locktoken>
        <D:lockroot><D:href>\(href)</D:href></D:lockroot>
        </D:activelock></D:lockdiscovery></D:prop>
        """
    }

    private static let emptyPropPatch = """
    <?xml version="1.0" encoding="utf-8"?>
    <D:multistatus xmlns:D="DAV:"><D:response><D:href>/</D:href>
    <D:propstat><D:prop/><D:status>HTTP/1.1 403 Forbidden</D:status></D:propstat>
    </D:response></D:multistatus>
    """

    private static func responseXML(href: String, entry: FsEntry) -> String {
        var props = "<D:displayname>\(escape(entry.name))</D:displayname>"
        props += "<D:getlastmodified>\(httpDate(entry.modified))</D:getlastmodified>"
        if entry.isDirectory {
            props += "<D:resourcetype><D:collection/></D:resourcetype>"
            props += "<D:getcontentlength>0</D:getcontentlength>"
        } else {
            props += "<D:resourcetype/>"
            props += "<D:getcontentlength>\(entry.size)</D:getcontentlength>"
            props += "<D:getetag>\(etag(entry))</D:getetag>"
        }
        return "<D:response><D:href>\(href)</D:href><D:propstat><D:prop>\(props)</D:prop>"
            + "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>\n"
    }

    private static func etag(_ entry: FsEntry) -> String {
        "\"\(entry.size)-\(Int(entry.modified.timeIntervalSince1970))\""
    }

    private func stripPrefix(_ decodedPath: String) -> String? {
        guard !mountPrefix.isEmpty else { return decodedPath }
        if decodedPath == mountPrefix { return "/" }
        if decodedPath.hasPrefix(mountPrefix + "/") {
            return String(decodedPath.dropFirst(mountPrefix.count))
        }
        return nil
    }

    private static func href(prefix: String, path: String, name: String?, isDirectory: Bool) -> String {
        let base = path == "/" ? "" : path
        let raw = name.map { "\(base)/\($0)" } ?? base
        let full = prefix.isEmpty ? raw : (raw.isEmpty ? prefix : prefix + raw)
        let encoded = full.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        return isDirectory ? encoded + "/" : (encoded.isEmpty ? "/" : encoded)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    static func decodePath(_ target: String) -> String {
        let raw = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        let decoded = raw.removingPercentEncoding ?? raw
        let trimmed = decoded.hasSuffix("/") && decoded.count > 1 ? String(decoded.dropLast()) : decoded
        return trimmed.isEmpty ? "/" : trimmed
    }

    /// `bytes=0-99` / `bytes=100-` / `bytes=-500`.
    static func parseRange(_ header: String, size: Int64) -> ClosedRange<Int64>? {
        guard header.hasPrefix("bytes="), size > 0 else { return nil }
        let spec = header.dropFirst("bytes=".count).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]), suffix > 0 else { return nil }
            return max(0, size - suffix)...(size - 1)
        }
        guard let start = Int64(parts[0]), start < size else { return nil }
        let end = parts[1].isEmpty ? size - 1 : min(Int64(parts[1]) ?? size - 1, size - 1)
        guard end >= start else { return nil }
        return start...end
    }

    private static func isEphemeralMeta(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name == ".DS_Store" || name == ".VolumeIcon.icns" || name.hasPrefix("._")
    }

    /// macOS indexer/trash trees that must never reach `/sdcard`; `.metadata_*`
    /// answers 200 to silence Spotlight.
    private static func blockedSystemPath(_ path: String) -> Int? {
        let name = (path as NSString).lastPathComponent
        if name.hasPrefix(".metadata_") { return 200 }
        let blocked: Set<String> = [
            ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100",
        ]
        if path.split(separator: "/").contains(where: { blocked.contains(String($0)) }) { return 404 }
        return nil
    }

    private static func mime(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? "application/octet-stream" : (UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream")
    }

    /// One formatter: a response head carries a Date and Finder sends many.
    private static let httpDateFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    private static func httpDate(_ date: Date) -> String {
        httpDateFormat.string(from: date)
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 207: return "Multi-Status"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        default: return "Status"
        }
    }
}
