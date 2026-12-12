import Foundation
import Network

/// Single-file LAN HTTP stream server for the Mac -> Android video handover.
/// One pinned file, token in the path, Range/206 support so mpv/VLC can seek.
/// Bound to the Wi-Fi IPv4 only while a stream offer is active; caller owns
/// the lifecycle (2-min idle TTL when untapped).
final class MacStreamServer {
    private let queue = DispatchQueue(label: "in.sj010.adbble.macstream", qos: .userInitiated)
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let lock = NSLock()

    private(set) var port: UInt16 = 0
    private(set) var lanIP: String?
    private var fileURL: URL?
    private var token = ""
    var onFirstStream: (() -> Void)?

    static func lanIPv4() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var best: String?
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard ifa.ifa_addr?.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en"), let addr = ifa.ifa_addr else { continue }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buf)
            guard ip != "127.0.0.1", !ip.hasPrefix("169.254.") else { continue }
            if name == "en0" { return ip }
            best = best ?? ip
        }
        return best
    }

    static func mime(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mkv": return "video/x-matroska"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "avi": return "video/x-msvideo"
        default: return "video/*"
        }
    }

    var urlString: String? {
        guard port > 0, let lanIP, let fileURL else { return nil }
        let name = fileURL.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileURL.lastPathComponent
        return "http://\(lanIP):\(port)/stream/\(token)/\(name)"
    }

    func start(file: URL, token: String) throws {
        stop()
        guard let ip = Self.lanIPv4() else { throw FsError.unreachable("No Wi-Fi IPv4 — connect Mac & phone to same Wi-Fi") }
        self.fileURL = file
        self.token = token
        self.lanIP = ip
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(IPv4Address(ip)!), port: .any)
        let listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } else if case .failed = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) != .timedOut, let raw = listener.port?.rawValue, raw > 0 else {
            listener.cancel()
            throw FsError.unreachable("Stream listener did not start")
        }
        self.listener = listener
        port = raw
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
        lock.lock()
        let conns = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        conns.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock(); connections[ObjectIdentifier(connection)] = connection; lock.unlock()
        connection.start(queue: queue)
        readRequest(connection, buffer: Data())
    }

    private func forget(_ connection: NWConnection) {
        lock.lock(); connections.removeValue(forKey: ObjectIdentifier(connection)); lock.unlock()
    }

    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, err in
            guard let self else { connection.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.handle(connection, head: Data(buf[..<end.lowerBound]))
                return
            }
            if err != nil || done || buf.count > 64 * 1024 { self.forget(connection); connection.cancel(); return }
            self.readRequest(connection, buffer: buf)
        }
    }

    private func handle(_ connection: NWConnection, head: Data) {
        guard let file = fileURL, let text = String(data: head, encoding: .utf8) else { forget(connection); connection.cancel(); return }
        let lines = text.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { forget(connection); connection.cancel(); return }
        let method = parts[0].uppercased()
        let path = WebDavServer.decodePath(String(parts[1]))
        guard method == "GET" || method == "HEAD", path.hasPrefix("/stream/\(token)/") else {
            respond(connection, status: 404, headers: [:], body: Data())
            return
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let size = Int64((try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? -1)
        guard size >= 0 else { respond(connection, status: 404, headers: [:], body: Data()); return }
        var status = 200
        var offset: Int64 = 0
        var length = size
        var extra: [String: String] = ["Content-Type": Self.mime(for: file.path), "Accept-Ranges": "bytes"]
        if let rangeHeader = headers["range"] {
            if let range = WebDavServer.parseRange(rangeHeader, size: size) {
                offset = range.lowerBound
                length = range.upperBound - range.lowerBound + 1
                status = 206
                extra["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound)/\(size)"
            } else {
                extra["Content-Range"] = "bytes */\(size)"
                respond(connection, status: 416, headers: extra, body: Data())
                return
            }
        }
        if method == "HEAD" {
            respond(connection, status: status, headers: extra, body: Data(), contentLength: length)
            return
        }
        onFirstStream?()
        sendFile(connection, file: file, offset: offset, length: length, status: status, headers: extra)
    }

    private func sendFile(_ connection: NWConnection, file: URL, offset: Int64, length: Int64, status: Int, headers: [String: String]) {
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { forget(connection); connection.cancel(); return }
        sendHead(connection, status: status, headers: headers, length: length) { [weak self] ok in
            guard let self, ok else { close(fd); self?.forget(connection); connection.cancel(); return }
            var remaining = length
            func pump() {
                guard remaining > 0 else { close(fd); self.forget(connection); connection.cancel(); return }
                var chunk = Data(count: min(256 * 1024, Int(remaining)))
                let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
                guard n > 0 else { close(fd); self.forget(connection); connection.cancel(); return }
                chunk.count = n
                remaining -= Int64(n)
                connection.send(content: chunk, completion: .contentProcessed { err in
                    guard err == nil else { close(fd); self.forget(connection); connection.cancel(); return }
                    pump()
                })
            }
            lseek(fd, offset, SEEK_SET)
            pump()
        }
    }

    private func sendHead(_ connection: NWConnection, status: Int, headers: [String: String], length: Int64, done: @escaping (Bool) -> Void) {
        var all = headers
        all["Content-Length"] = String(length)
        all["Connection"] = "close"
        all["Server"] = "AdbBle"
        let reason = status == 206 ? "Partial Content" : status == 404 ? "Not Found" : status == 416 ? "Range Not Satisfiable" : "OK"
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in all { text += "\(k): \(v)\r\n" }
        text += "\r\n"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { done($0 == nil) })
    }

    private func respond(_ connection: NWConnection, status: Int, headers: [String: String], body: Data, contentLength: Int64? = nil) {
        sendHead(connection, status: status, headers: headers, length: contentLength ?? Int64(body.count)) { [weak self] _ in
            guard let self else { connection.cancel(); return }
            if body.isEmpty {
                self.forget(connection)
                connection.cancel()
                return
            }
            connection.send(content: body, completion: .contentProcessed { _ in
                self.forget(connection)
                connection.cancel()
            })
        }
    }
}
