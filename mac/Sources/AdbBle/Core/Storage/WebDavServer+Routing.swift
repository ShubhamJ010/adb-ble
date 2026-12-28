import Foundation
import Network
import UniformTypeIdentifiers

extension WebDavServer {
    func route(method: String, path: String, headers: [String: String], connection: NWConnection) async {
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

    func gateStatus(method: String, headers: [String: String])
        -> (status: Int, headers: [String: String])? {
        if let requiredAuth, headers["authorization"] != requiredAuth {
            return (401, ["WWW-Authenticate": "Basic realm=\"AdbBle\""])
        }
        if isBlocked?() == true { return (403, [:]) }
        if isReadOnly, Self.mutatingMethods.contains(method) { return (403, [:]) }
        return nil
    }

    static func httpStatus(for error: Error) -> Int {
        switch error as? FsError {
        case .needsPermission: return 403
        case .failed(let code) where (400..<600).contains(code): return code
        default: return 500
        }
    }

    // MARK: - WebDAV verbs

    func propfind(path: String, depth: Int, connection: NWConnection) async throws {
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
    func respondLock(path: String, connection: NWConnection) {
        let token = "opaquelocktoken:\(UUID().uuidString)"
        let href = Self.href(prefix: mountPrefix, path: path, name: nil, isDirectory: false)
        respond(connection, status: 200,
                headers: ["Lock-Token": "<\(token)>", "Content-Type": Self.xmlType],
                body: Data(Self.lockXML(href: href, token: token).utf8))
    }

    func respondPropPatch(_ connection: NWConnection) {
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

    static func multistatus(_ responses: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
        \(responses)</D:multistatus>
        """.utf8)
    }

    func get(path: String, headers: [String: String], head: Bool, connection: NWConnection) async throws {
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

    func handleEphemeral(method: String, path: String, headers: [String: String], connection: NWConnection) {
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

    func getEphemeral(_ path: String) -> (data: Data, modified: Date)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return ephemeralFiles[path]
    }

    func setEphemeral(_ path: String, data: Data) -> Bool {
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

    func removeEphemeral(_ path: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let removed = ephemeralFiles.removeValue(forKey: path) else { return false }
        ephemeralBytes -= removed.data.count
        return true
    }

    // MARK: - Listings

    func list(_ path: String) async throws -> [FsEntry] {
        if let hit = cachedEntries(path) { return hit }
        let entries = try await backend.list(path)
        storeEntries(path, entries)
        return entries
    }

    // Locking stays in synchronous helpers: `NSLock.lock` is banned in async code.
    func cachedEntries(_ path: String) -> [FsEntry]? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let hit = cache[path], hit.expiry > Date() else { return nil }
        return hit.entries
    }

    func storeEntries(_ path: String, _ entries: [FsEntry]) {
        cacheLock.lock()
        cache[path] = (Date().addingTimeInterval(listingCacheTTL), entries)
        cacheLock.unlock()
    }

    func stat(_ path: String) async throws -> FsEntry {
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

}
