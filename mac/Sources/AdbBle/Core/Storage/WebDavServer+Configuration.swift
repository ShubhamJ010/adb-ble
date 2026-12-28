import Foundation
import Network
import UniformTypeIdentifiers

extension WebDavServer {
    var requiredAuth: String? {
        get { configLock.lock(); defer { configLock.unlock() }; return _requiredAuth }
        set { configLock.lock(); _requiredAuth = newValue; configLock.unlock() }
    }
    /// When true, every request gets 403 (Mac screen locked gate).
    /// Set once before start; the closure itself reads locked state.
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
    var loopbackURL: String? { urlString(host: "127.0.0.1") }

    /// URL on the bound LAN host (phone→Mac share). Falls back to loopback.
    var publicURL: String? { urlString(host: bindHostString ?? "127.0.0.1") }

    func urlString(host: String) -> String? {
        guard port > 0 else { return nil }
        let prefix = mountPrefix.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? mountPrefix
        return "http://\(host):\(port)\(prefix)/"
    }

    /// How long a socket waits for its next request. WebDAVFS pools sockets, so
    /// without this a finished mount would leak descriptors for the app's life.
    /// A request in flight is never interrupted: the clock only runs between one
    /// response and the next request head.
    static func transferRate(bytes: Int64, seconds: TimeInterval) -> Double? {
        guard bytes >= 512 * 1024, seconds >= 0.05 else { return nil }
        return Double(bytes) / seconds
    }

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

    func reportTransfer(bytes: Int64, since start: Date, download: Bool) -> Double? {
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

    func tryStart(port: NWEndpoint.Port) throws -> (listener: NWListener, port: UInt16)? {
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

    func registerUpload(_ upload: Upload) {
        stateLock.lock()
        uploads[ObjectIdentifier(upload)] = upload
        stateLock.unlock()
    }

    func retire(_ upload: Upload) {
        stateLock.lock()
        uploads.removeValue(forKey: ObjectIdentifier(upload))
        stateLock.unlock()
    }

    // MARK: - Idle sockets

    func armIdleClose(_ connection: NWConnection) {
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

    func disarmIdleClose(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        stateLock.lock()
        if let generation = idleGenerations[key] {
            idleGenerations[key] = generation + 1
        }
        stateLock.unlock()
    }

    func forgetConnection(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        stateLock.lock()
        idleGenerations.removeValue(forKey: key)
        connections.removeValue(forKey: key)
        stateLock.unlock()
    }

    /// Terminal for a socket whose request can no longer be served: a body may
    /// still be unread, so it is never handed back to the keep-alive loop.
    func drop(_ connection: NWConnection) {
        forgetConnection(connection)
        connection.cancel()
    }

    func invalidateCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheLock.unlock()
    }

    // MARK: - Connection handling

    func accept(_ connection: NWConnection) {
        stateLock.lock()
        connections[ObjectIdentifier(connection)] = connection
        stateLock.unlock()
        connection.start(queue: queue)
        readHead(connection, buffer: Data())
    }

    func readHead(_ connection: NWConnection, buffer: Data) {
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

    func handleHead(_ connection: NWConnection, head: Data, bodyPrefix: Data) {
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

}
