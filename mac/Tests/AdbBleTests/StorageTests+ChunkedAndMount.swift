import Foundation
import Network
import XCTest
@testable import AdbBle

extension StorageTests {
    func testChunkedPutStreamsAllBytes() async throws {
        let stub = try StubPhoneFs()
        defer { stub.stop() }

        let server = WebDavServer(fs: PhoneFs(ip: "127.0.0.1", port: Int(stub.port), token: "test-token"),
                                shareName: "OnePlus 8T")
        try server.start()
        defer { server.stop() }

        let chunkA = Data(repeating: 0x41, count: 16_384)
        let chunkB = Data(repeating: 0x42, count: 7_777)
        let expected = chunkA + chunkB

        let queue = DispatchQueue(label: "dav.chunked.test")
        let conn = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: server.port)!, using: .tcp)
        let done = DispatchSemaphore(value: 0)
        var statusLine = ""

        conn.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            let head = "PUT /OnePlus%208T/chunked.bin HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            var body = Data(head.utf8)
            body.append(Data("4000\r\n".utf8))
            body.append(chunkA)
            body.append(Data("\r\n1e61\r\n".utf8))
            body.append(chunkB)
            body.append(Data("\r\n0\r\n\r\n".utf8))
            conn.send(content: body, completion: .contentProcessed { _ in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    statusLine = String(decoding: data ?? Data(), as: UTF8.self)
                    done.signal()
                }
            })
        }
        conn.start(queue: queue)
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        conn.cancel()
        XCTAssertTrue(statusLine.contains("201 Created"), statusLine)
        XCTAssertEqual(stub.lastUploadedData, expected)
    }

    func testMalformedChunkedPutAbortsAndCloses() async throws {
        let stub = try StubPhoneFs()
        defer { stub.stop() }
        let server = WebDavServer(fs: PhoneFs(ip: "127.0.0.1", port: Int(stub.port), token: "test-token"))
        try server.start()
        defer { server.stop() }

        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: server.port)!, using: .tcp)
        defer { connection.cancel() }
        let ready = expectation(description: "tcp ready")
        connection.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        connection.start(queue: .global())
        await fulfillment(of: [ready], timeout: 3)

        let raw = "PUT /bad.bin HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n"
        connection.send(content: Data(raw.utf8), completion: .contentProcessed { _ in })
        let received = expectation(description: "response received")
        var reply = ""
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
            reply = String(decoding: data ?? Data(), as: UTF8.self)
            received.fulfill()
        }
        await fulfillment(of: [received], timeout: 3)

        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 400 "), reply)
        XCTAssertTrue(reply.lowercased().contains("connection: close"), reply)
        XCTAssertEqual(stub.lastUploadedData, Data())
    }

    /// Missing entries must return 404 rather than 500 so Finder and ditto handle negative stats cleanly.
    func testMissingResourceReturns404() async throws {
        let stub = try StubPhoneFs()
        defer { stub.stop() }

        let server = WebDavServer(fs: PhoneFs(ip: "127.0.0.1", port: Int(stub.port), token: "test-token"),
                                shareName: "OnePlus 8T")
        try server.start()
        defer { server.stop() }

        let url = URL(string: "http://127.0.0.1:\(server.port)/OnePlus%208T/does-not-exist.bin")!
        var req = URLRequest(url: url)
        req.httpMethod = "PROPFIND"
        req.setValue("0", forHTTPHeaderField: "Depth")
        let (_, resp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 404)
    }

    func testVolumeCustomIcon() throws {
        let stub = try StubPhoneFs()
        defer { stub.stop() }
        let server = WebDavServer(fs: PhoneFs(ip: "127.0.0.1", port: Int(stub.port), token: "test-token"),
                                shareName: "IconTest")
        try server.start()
        defer { server.stop() }
        let path = try StorageMount.mount(port: server.port, shareName: "IconTest")
        defer { StorageMount.unmount(path: path) }
        // `setIcon` can lose the race against DiskArbitration registering the
        // fresh volume, so the intent here is "applies once Finder sees it".
        var applied = false
        for _ in 0..<20 where !applied {
            applied = StorageMount.applyPhoneIcon(to: path)
            if !applied { usleep(100_000) }
        }
        XCTAssertTrue(applied)
        XCTAssertEqual(stub.putCount, 0)
    }

    /// The launch sweep must only claim mounts this app could have created, so a
    /// real remote WebDAV share is never touched.
    func testMountDoctorClaimsOnlyOwnOrigins() {
        XCTAssertEqual(StorageMountDoctor.loopbackOrigin("http://127.0.0.1:55223/TestIcon/")?.port, 55223)
        XCTAssertEqual(
            StorageMountDoctor.loopbackOrigin("http://SJs-OnePlus-8T.local:55222/Phone/")?.host,
            "sjs-oneplus-8t.local"
        )
        XCTAssertEqual(StorageMountDoctor.loopbackOrigin("http://localhost:9000/x/")?.host, "localhost")
        XCTAssertNil(StorageMountDoctor.loopbackOrigin("https://dav.example.com/share/"))
        XCTAssertNil(StorageMountDoctor.loopbackOrigin("not a url"))
    }

    /// A dead origin must read as dead: this is the decision that lets the sweep
    /// kill a helper, so a false positive would unmount a working share.
    func testMountDoctorProbesLiveListener() throws {
        let stub = try StubPhoneFs()
        defer { stub.stop() }
        let server = WebDavServer(
            fs: PhoneFs(ip: "127.0.0.1", port: Int(stub.port), token: "test-token"),
            shareName: "Doctor"
        )
        try server.start()
        let port = Int(server.port)
        XCTAssertTrue(StorageMountDoctor.isListening(host: "127.0.0.1", port: port))

        // `NWListener.cancel()` releases the port asynchronously, so poll rather
        // than asserting on the next instant.
        server.stop()
        var closed = false
        for _ in 0..<40 where !closed {
            closed = !StorageMountDoctor.isListening(host: "127.0.0.1", port: port)
            if !closed { usleep(50_000) }
        }
        XCTAssertTrue(closed)
    }

    /// End-to-end: a mount whose server died must be detected and detached, not
    /// left behind to wedge every app that stats `/Volumes`.
    func testMountDoctorClearsDeadMount() throws {
        let server = WebDavServer(
            fs: PhoneFs(ip: "127.0.0.1", port: 1, token: "dead"),
            shareName: "SweepTest"
        )
        try server.start()
        let path = try StorageMount.mount(port: server.port, shareName: "SweepTest")
        defer { StorageMount.unmount(path: path) }
        let port = Int(server.port)

        server.stop()
        for _ in 0..<40 where StorageMountDoctor.isListening(host: "127.0.0.1", port: port) {
            usleep(50_000)
        }
        XCTAssertFalse(StorageMountDoctor.isListening(host: "127.0.0.1", port: port))

        let outcome = StorageMountDoctor.sweepStaleLoopbackMounts()
        XCTAssertTrue(outcome.cleared.contains(path), "cleared=\(outcome.cleared) stuck=\(outcome.stuck)")
    }

    func testParsesPhoneStat() throws {
        let withPart = try PhoneFs.parseStat("f|1024|1700000000000|clip.mov|512")
        XCTAssertFalse(withPart.isDirectory)
        XCTAssertEqual(withPart.size, 1024)
        XCTAssertEqual(withPart.partSize, 512)
        XCTAssertEqual(withPart.modified, Date(timeIntervalSince1970: 1_700_000_000))

        // A staged `.part` file whose final target does not exist yet still
        // reports size=0 and its staged byte count.
        let stagedOnly = try PhoneFs.parseStat("f|0|0|clip.mov|262144")
        XCTAssertFalse(stagedOnly.isDirectory)
        XCTAssertEqual(stagedOnly.size, 0)
        XCTAssertEqual(stagedOnly.partSize, 262_144)

        let legacy = try PhoneFs.parseStat("f|42|1700000000000|old.txt")
        XCTAssertEqual(legacy.size, 42)
        XCTAssertEqual(legacy.partSize, 0)

        let dir = try PhoneFs.parseStat("d|1700000000000|DCIM")
        XCTAssertTrue(dir.isDirectory)
        XCTAssertEqual(dir.partSize, 0)
        XCTAssertEqual(dir.modified, Date(timeIntervalSince1970: 1_700_000_000))

        XCTAssertThrowsError(try PhoneFs.parseStat("garbage"))
    }

    // MARK: - files.find walk

    func entry(_ name: String, dir: Bool = false, size: Int64 = 10,
               modified: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> FsEntry {
        FsEntry(name: name, isDirectory: dir, size: dir ? 0 : size, modified: modified)
    }

    func testFindWalkFiltersPrunesAndEarlyExits() async throws {
        let tree: [String: [FsEntry]] = [
            "/": [entry("Download", dir: true), entry("Android", dir: true), entry("root.txt")],
            "/Download": [entry("PAN_card.jpg", size: 100), entry("note.txt"), entry(".trash", dir: true)],
            "/Download/.trash": [entry("pan_hidden.jpg")],
            "/Android": [entry("data", dir: true)],
            "/Android/data": [entry("pan_data.jpg")]
        ]
        final class Counter: @unchecked Sendable {
            var listed: [String] = []
            let lock = NSLock()
        }
        let counter = Counter()
        let lister: (String) async throws -> [FsEntry] = { path in
            counter.lock.lock(); counter.listed.append(path); counter.lock.unlock()
            guard let entries = tree[path] else { throw FsError.failed(404) }
            return entries
        }

        var query = PhoneFs.FindQuery()
        query.pattern = "pan"
        query.extensions = ["jpg"]
        let found = try await PhoneFs.walk(query: query, list: lister)
        XCTAssertEqual(found.hits.map(\.path), ["/Download/PAN_card.jpg"])
        XCTAssertFalse(found.truncated)
        XCTAssertTrue(found.errors.isEmpty)
        XCTAssertFalse(counter.listed.contains("/Download/.trash"), "pruned junk dirs are never listed")
        XCTAssertFalse(counter.listed.contains("/Android/data"), "pruned paths are never listed")

        // Reaching maxResults with unexplored dirs pending is truncated.
        var capped = PhoneFs.FindQuery()
        capped.wantDirectory = false
        capped.maxResults = 1
        let first = try await PhoneFs.walk(query: capped, list: lister)
        XCTAssertEqual(first.hits.count, 1)
        XCTAssertTrue(first.truncated)
    }

    func testFindWalkRecordsSubdirErrorsAndThrowsOnMissingRoot() async throws {
        let tree: [String: [FsEntry]] = [
            "/": [entry("Download", dir: true), entry("ok.txt")],
        ]
        let lister: (String) async throws -> [FsEntry] = { path in
            guard let entries = tree[path] else {
                throw FsError.failed(path == "/nope" ? 404 : 500)
            }
            return entries
        }
        var filesOnly = PhoneFs.FindQuery()
        filesOnly.wantDirectory = false
        let found = try await PhoneFs.walk(query: filesOnly, list: lister)
        XCTAssertEqual(found.hits.map(\.path), ["/ok.txt"])
        XCTAssertEqual(found.errors.count, 1)
        XCTAssertTrue(found.errors.first?.contains("/Download") == true)
        XCTAssertTrue(found.truncated)

        do {
            _ = try await PhoneFs.walk(query: PhoneFs.FindQuery(root: "/nope"), list: lister)
            XCTFail("missing root must throw")
        } catch FsError.failed(404) {
            // expected: fail fast before any fan-out
        }
    }

    func testFindWalkDeadlineTruncates() async throws {
        let tree: [String: [FsEntry]] = [
            "/": [entry("A", dir: true)],
            "/A": [entry("B", dir: true)],
            "/A/B": [entry("deep.txt")],
        ]
        let lister: (String) async throws -> [FsEntry] = { path in
            try await Task.sleep(for: .milliseconds(150))
            guard let entries = tree[path] else { throw FsError.failed(404) }
            return entries
        }
        var query = PhoneFs.FindQuery()
        query.timeout = 0.05
        let found = try await PhoneFs.walk(query: query, list: lister)
        XCTAssertTrue(found.truncated)
        XCTAssertEqual(found.scannedDirs, 1, "deadline stops descent after the slow root listing")
    }

    func testListingCacheTTLAndInvalidate() {
        let cache = FsListingCache(ttl: 60)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = [entry("a.jpg")]
        cache.store(entries, for: "/Download", now: now)
        XCTAssertEqual(cache.entries(for: "/Download", now: now.addingTimeInterval(59))?.first?.name, "a.jpg")
        XCTAssertNil(cache.entries(for: "/Download", now: now.addingTimeInterval(61)))

        cache.store(entries, for: "/Download", now: now)
        cache.store(entries, for: "/Other", now: now)
        cache.invalidate("/Download/new.jpg")
        XCTAssertNil(cache.entries(for: "/Download", now: now), "write invalidates parent listing")
        XCTAssertNotNil(cache.entries(for: "/Other", now: now))
    }

    func testResumedUploadSendsOnlyTailAndReportsTotalProgress() async throws {
        let stub = try StubPhoneFs()
        defer { stub.stop() }

        let totalSize = 600_000
        let resumeAt = 200_000
        var bytes = Data(count: totalSize)
        for i in 0..<totalSize {
            bytes[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7)
        }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("adbble-resume-unit-\(UUID().uuidString).bin")
        try bytes.write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }

        let fs = PhoneFs(ip: "127.0.0.1", port: Int(stub.port), token: "test-token")
        var seenProgress: [Int64] = []
        try await fs.write("/Download/resume.bin", fromFile: temp, share: true, resumeFrom: Int64(resumeAt)) { sent in
            seenProgress.append(sent)
        }

        XCTAssertEqual(stub.putCount, 1)
        XCTAssertEqual(stub.lastRangeHeader, "bytes=\(resumeAt)-")
        XCTAssertEqual(stub.lastUploadedData, bytes.dropFirst(resumeAt))
        XCTAssertEqual(seenProgress.first, Int64(resumeAt))
        XCTAssertEqual(seenProgress.last, Int64(totalSize))
    }

}
