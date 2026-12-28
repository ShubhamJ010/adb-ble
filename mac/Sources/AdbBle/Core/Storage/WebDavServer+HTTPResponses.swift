import Foundation
import Network
import UniformTypeIdentifiers

extension WebDavServer {
    enum UploadFraming: CustomStringConvertible {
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
    final class Upload {
        let server: WebDavServer
        let connection: NWConnection
        let path: String
        let file: URL
        let handle: FileHandle
        let framing: UploadFraming
        var remaining: Int64
        var buffer = Data()

        var chunked: Bool {
            if case .chunked = framing { return true }
            return false
        }

        var chunkRemaining: Int?
        var finished = false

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
        func drain() {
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
        func consume(_ count: Int) {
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
        func pump() {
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
        func write(_ data: Data) {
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

        func finish() {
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

        func abort(status: Int = 400) {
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

    func respond(_ connection: NWConnection, status: Int, headers: [String: String] = [:], body: Data = Data(), closeAfterSend: Bool = false) {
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

    func sendHead(_ connection: NWConnection, status: Int, headers: [String: String], length: Int64) async -> Bool {
        await send(connection, Data(Self.headString(status: status, headers: headers, length: length).utf8))
    }

    func send(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    static func headString(status: Int, headers: [String: String], length: Int64?) -> String {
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

    static func lockXML(href: String, token: String) -> String {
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

    static func responseXML(href: String, entry: FsEntry) -> String {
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

    static func etag(_ entry: FsEntry) -> String {
        "\"\(entry.size)-\(Int(entry.modified.timeIntervalSince1970))\""
    }

    func stripPrefix(_ decodedPath: String) -> String? {
        guard !mountPrefix.isEmpty else { return decodedPath }
        if decodedPath == mountPrefix { return "/" }
        if decodedPath.hasPrefix(mountPrefix + "/") {
            return String(decodedPath.dropFirst(mountPrefix.count))
        }
        return nil
    }

}
