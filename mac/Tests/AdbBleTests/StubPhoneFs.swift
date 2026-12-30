import Foundation
import Network
import XCTest
@testable import AdbBle

/// Checks for the storage bridge: the pure parsing that decides what Finder
/// sees, plus a full WebDAV round trip against a stub of the phone's `/fs` API.
final class StubPhoneFs {
    var port: UInt16 = 0
    var putCount = 0
    var lastUploadedData = Data()
    var lastRangeHeader: String?
    let listener: NWListener
    let queue = DispatchQueue(label: "stub.phone.fs")
    let largeSize: Int

    init(largeSize: Int = 0) throws {
        self.largeSize = largeSize
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)

        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.serve(connection)
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 3)
        port = listener.port?.rawValue ?? 0
    }

    func stop() {
        listener.cancel()
    }

    func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data())
    }

    func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, _ in
            guard let self else { connection.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let headEnd = buf.range(of: Data("\r\n\r\n".utf8)),
               let headText = String(data: buf[..<headEnd.lowerBound], encoding: .utf8) {
                let contentLen = headText.components(separatedBy: "\r\n").dropFirst()
                    .first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "") } ?? 0
                let body = Data(buf[headEnd.upperBound...])
                if body.count >= contentLen {
                    let requestLine = headText.components(separatedBy: "\r\n").first ?? ""
                    let parts = requestLine.split(separator: " ")
                    let method = parts.first.map(String.init) ?? "GET"
                    let target = parts.count > 1 ? String(parts[1]) : ""
                    let status = headText.lowercased().contains("x-phone-token: test-token") ? 200 : 401
                    if method == "PUT" {
                        self.putCount += 1
                        self.lastUploadedData = Data(body.prefix(contentLen))
                        self.lastRangeHeader = headText.components(separatedBy: "\r\n").dropFirst()
                            .first { $0.lowercased().hasPrefix("range:") }?
                            .split(separator: ":", maxSplits: 1).last?
                            .trimmingCharacters(in: .whitespaces)
                    }
                    self.respond(connection, status: status, method: method, target: target)
                    return
                }
            }
            if isComplete { connection.cancel(); return }
            self.receiveRequest(connection, buffer: buf)
        }
    }

    func respond(_ connection: NWConnection, status: Int, method: String, target: String) {
        var code = status
        var body = Data()
        var extra = ""

        if status == 200, method == "PUT", target.hasPrefix("/fs/raw") {
            code = 201
        } else if status == 200, target.hasPrefix("/fs/list") {
            var listing = "f|5|1700000000000|hello.txt\nd|1700000000000|sub\n"
            if largeSize > 0 {
                listing += "f|\(largeSize)|1700000000000|big.bin\n"
            }
            body = Data(listing.utf8)
        } else if status == 200, target.hasPrefix("/fs/raw"), target.contains("big.bin") {
            code = 206
            body = Data(repeating: 0x5A, count: largeSize)
            extra = "Content-Range: bytes 0-\(max(0, largeSize - 1))/\(largeSize)\r\n"
        } else if status == 200, target.hasPrefix("/fs/raw"), target.contains("hello.txt") {
            code = 206
            body = Data("ell".utf8)
            extra = "Content-Range: bytes 1-3/5\r\n"
        } else if status == 200 {
            code = 404
        }

        var head = "HTTP/1.1 \(code) X\r\nContent-Length: \(body.count)\r\n\(extra)Connection: close\r\n\r\n"
        if code == 206 { head = head.replacingOccurrences(of: "206 X", with: "206 Partial Content") }
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
    }
}
