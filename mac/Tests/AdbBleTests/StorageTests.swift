import Foundation
import Network
import XCTest
@testable import AdbBle

/// Checks for the storage bridge: the pure parsing that decides what Finder
/// sees, plus a full WebDAV round trip against a stub of the phone's `/fs` API.
final class StorageTests: XCTestCase {
    func testParsesPhoneListing() {
        let file = PhoneFs.parseEntry("f|42|1700000000000|My%20Photo.jpg")
        XCTAssertEqual(file?.name, "My Photo.jpg")
        XCTAssertEqual(file?.size, 42)
        XCTAssertEqual(file?.isDirectory, false)

        let dir = PhoneFs.parseEntry("d|1700000000000|DCIM")
        XCTAssertEqual(dir?.name, "DCIM")
        XCTAssertEqual(dir?.isDirectory, true)

        let plus = PhoneFs.parseEntry("f|10|1700000000000|a%2Bb+c.mp4")
        XCTAssertEqual(plus?.name, "a+b c.mp4")

        XCTAssertNil(PhoneFs.parseEntry("garbage"))
    }

    func testShareManifestCarriesBatchAndLive() throws {
        let json = #"{"batch":"calm_heron_20261208_143005","live":true,"items":[{"id":"ab12cd34","name":"clip.mov","size":2048,"mime":"video/quicktime"}]}"#
        let manifest = try JSONDecoder().decode(ShareManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.batch, "calm_heron_20261208_143005")
        XCTAssertTrue(manifest.isLive)
        XCTAssertEqual(manifest.items.count, 1)
        XCTAssertEqual(manifest.items[0].name, "clip.mov")
        XCTAssertEqual(manifest.items[0].size, 2048)
    }

    func testShareBatchNameIsHumanReadable() {
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 8
        components.hour = 14
        components.minute = 30
        components.second = 5
        let date = Calendar(identifier: .gregorian).date(from: components) ?? Date()
        XCTAssertEqual(
            AppModel.batchFolderName(now: date, words: ("calm", "heron")),
            "calm_heron_20261208_143005"
        )
        XCTAssertEqual(AppModel.pillTitle(forBatch: "calm_heron_20261208_143005"), "calm_heron")
        XCTAssertEqual(AppModel.pillTitle(forBatch: "holiday.mov"), "holiday.mov")

        // Generated names stay lowercase snake_case with no spaces or punctuation.
        let generated = AppModel.batchFolderName(now: date)
        XCTAssertEqual(generated, generated.lowercased())
        XCTAssertNil(generated.rangeOfCharacter(from: CharacterSet(charactersIn: " .-:/")))
        XCTAssertEqual(generated.split(separator: "_").count, 4)
        XCTAssertEqual(AppModel.safeFileName("a/b.txt"), "b.txt")
        XCTAssertEqual(AppModel.safeFileName(""), "shared_file")
    }

    func testParsesRangeHeaders() {
        XCTAssertEqual(WebDavServer.parseRange("bytes=0-99", size: 1000), 0...99)
        XCTAssertEqual(WebDavServer.parseRange("bytes=900-", size: 1000), 900...999)
        XCTAssertEqual(WebDavServer.parseRange("bytes=-100", size: 1000), 900...999)
        XCTAssertEqual(WebDavServer.parseRange("bytes=990-5000", size: 1000), 990...999)
        XCTAssertNil(WebDavServer.parseRange("bytes=2000-", size: 1000))
        XCTAssertNil(WebDavServer.parseRange("items=0-1", size: 1000))
    }

    func testMacStreamServerServesRangeAnd404() async throws {
        guard MacStreamServer.lanIPv4() != nil else { throw XCTSkip("no Wi-Fi IPv4") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("clip.mp4")
        try Data("0123456789".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let server = MacStreamServer()
        defer { server.stop() }
        try server.start(file: file, token: "tok123")
        let base = try XCTUnwrap(server.urlString)
        var ranged = URLRequest(url: URL(string: base)!)
        ranged.setValue("bytes=2-5", forHTTPHeaderField: "Range")
        let (body, rangedResponse) = try await URLSession.shared.data(for: ranged)
        XCTAssertEqual((rangedResponse as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "2345")
        let (_, badResponse) = try await URLSession.shared.data(for: URLRequest(url: URL(string: base.replacingOccurrences(of: "tok123", with: "wrong"))!))
        XCTAssertEqual((badResponse as? HTTPURLResponse)?.statusCode, 404)
    }

    func testDecodesDavPaths() {
        XCTAssertEqual(WebDavServer.decodePath("/DCIM/Camera/"), "/DCIM/Camera")
        XCTAssertEqual(WebDavServer.decodePath("/My%20Photo.jpg"), "/My Photo.jpg")
        XCTAssertEqual(WebDavServer.decodePath("/"), "/")
        XCTAssertEqual(WebDavServer.decodePath("/a%2Fb?x=1"), "/a/b")
    }

    /// The Wi-Fi pill reports the best real WebDAV transfer on the link, so a
    /// tiny file (pure per-request overhead) must never set a peak.
    func testTransferRateNeedsARealTransfer() {
        XCTAssertEqual(WebDavServer.transferRate(bytes: 10 * 1024 * 1024, seconds: 1) ?? 0, 10_485_760, accuracy: 1)
        XCTAssertNil(WebDavServer.transferRate(bytes: 4 * 1024, seconds: 1))
        XCTAssertNil(WebDavServer.transferRate(bytes: 10 * 1024 * 1024, seconds: 0.01))
        XCTAssertNil(WebDavServer.transferRate(bytes: 0, seconds: 5))
    }

    func testWebDavBridgesListAndRange() async throws {
        let stub = try StubPhoneFs()
        defer { stub.stop() }

        let server = WebDavServer(fs: PhoneFs(ip: "127.0.0.1", port: Int(stub.port), token: "test-token"))
        try server.start()
        defer { server.stop() }

        var propfind = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/")!)
        propfind.httpMethod = "PROPFIND"
        propfind.setValue("1", forHTTPHeaderField: "Depth")
        let (xmlData, propfindResponse) = try await URLSession.shared.data(for: propfind)
        let xml = String(decoding: xmlData, as: UTF8.self)
        XCTAssertEqual((propfindResponse as? HTTPURLResponse)?.statusCode, 207)
        XCTAssertTrue(xml.contains("<D:href>/hello.txt</D:href>"), xml)
        XCTAssertTrue(xml.contains("<D:getcontentlength>5</D:getcontentlength>"), xml)
        XCTAssertTrue(xml.contains("<D:href>/sub/</D:href>"), xml)

        var canonicalProp = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/HELLO.TXT")!)
        canonicalProp.httpMethod = "PROPFIND"
        canonicalProp.setValue("0", forHTTPHeaderField: "Depth")
        let (canonicalData, canonicalResp) = try await URLSession.shared.data(for: canonicalProp)
        XCTAssertEqual((canonicalResp as? HTTPURLResponse)?.statusCode, 207)
        XCTAssertTrue(String(decoding: canonicalData, as: UTF8.self).contains("<D:href>/hello.txt</D:href>"))

        var head = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/hello.txt")!)
        head.httpMethod = "HEAD"
        let (_, headResp) = try await URLSession.shared.data(for: head)
        let headEtag = try XCTUnwrap((headResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"))
        XCTAssertTrue(String(decoding: canonicalData, as: UTF8.self).contains("<D:getetag>\(headEtag)</D:getetag>"))

        XCTAssertEqual(server.destinationPath(["destination": "http://127.0.0.1:8080/My Folder/a #1 100%.txt"]), "/My Folder/a #1 100%.txt")
        XCTAssertEqual(server.destinationPath(["destination": "http://127.0.0.1:8080/My%20Folder/file.txt"]), "/My Folder/file.txt")

        var ranged = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/hello.txt")!)
        ranged.setValue("bytes=1-3", forHTTPHeaderField: "Range")
        let (body, getResponse) = try await URLSession.shared.data(for: ranged)
        XCTAssertEqual((getResponse as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual((getResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"), headEtag)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "ell")

        var noise = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/.DS_Store")!)
        noise.httpMethod = "GET"
        let (_, noiseResponse) = try await URLSession.shared.data(for: noise)
        XCTAssertEqual((noiseResponse as? HTTPURLResponse)?.statusCode, 404)
    }

    func testWebDavShareNamePrefixAndSanitization() async throws {
        XCTAssertEqual(StorageMount.sanitizedShareName("SJ's OnePlus 8T"), "SJ's OnePlus 8T")
        XCTAssertEqual(StorageMount.sanitizedShareName("a/b:c"), "a-b-c")
        XCTAssertEqual(StorageMount.sanitizedShareName("   "), "Phone Storage")
        XCTAssertEqual(StorageMount.sanitizedShareName(nil), "Phone Storage")
        XCTAssertEqual(LocalBonjourHost.hostLabel(from: "SJ's OnePlus 8T"), "SJs-OnePlus-8T")
        XCTAssertEqual(LocalBonjourHost.hostLabel(from: "   "), "Phone")

        let hostAlias = LocalBonjourHost(shareName: "OnePlus 8T", port: 59999)
        XCTAssertEqual(hostAlias?.fqdn, "OnePlus-8T.local")
        hostAlias?.stop()

        let stub = try StubPhoneFs()
        defer { stub.stop() }

        let server = WebDavServer(fs: PhoneFs(ip: "127.0.0.1", port: Int(stub.port), token: "test-token"),
                                shareName: "OnePlus 8T")
        try server.start()
        defer { server.stop() }

        var propfind = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/OnePlus%208T/")!)
        propfind.httpMethod = "PROPFIND"
        propfind.setValue("1", forHTTPHeaderField: "Depth")
        let (xmlData, propfindResponse) = try await URLSession.shared.data(for: propfind)
        let xml = String(decoding: xmlData, as: UTF8.self)
        XCTAssertEqual((propfindResponse as? HTTPURLResponse)?.statusCode, 207)
        XCTAssertTrue(xml.contains("<D:href>/OnePlus%208T/</D:href>"), xml)
        XCTAssertTrue(xml.contains("<D:displayname>OnePlus 8T</D:displayname>"), xml)
        XCTAssertTrue(xml.contains("<D:href>/OnePlus%208T/hello.txt</D:href>"), xml)
        XCTAssertTrue(xml.contains("<D:href>/OnePlus%208T/sub/</D:href>"), xml)

        var ranged = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/OnePlus%208T/hello.txt")!)
        ranged.setValue("bytes=1-3", forHTTPHeaderField: "Range")
        let (body, getResponse) = try await URLSession.shared.data(for: ranged)
        XCTAssertEqual((getResponse as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "ell")

        var stray = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/hello.txt")!)
        stray.httpMethod = "GET"
        let (_, strayResponse) = try await URLSession.shared.data(for: stray)
        XCTAssertEqual((strayResponse as? HTTPURLResponse)?.statusCode, 404)
    }

    /// Keep-alive must not pool sockets forever: a quiet connection is closed,
    /// and a connection with a request on it is left alone.
    func testQuietConnectionIsClosed() async throws {
        let stub = try StubPhoneFs()
        defer { stub.stop() }

        let server = WebDavServer(fs: PhoneFs(ip: "127.0.0.1", port: Int(stub.port), token: "test-token"))
        server.idleTimeout = 0.4
        try server.start()
        defer { server.stop() }

        let queue = DispatchQueue(label: "dav.idle.test")
        let connection = NWConnection(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: server.port)!,
            using: .tcp
        )
        let sent = DispatchSemaphore(value: 0)
        connection.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            let request = Data("OPTIONS / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)
            connection.send(content: request, completion: .contentProcessed { _ in sent.signal() })
        }
        connection.start(queue: queue)
        XCTAssertEqual(sent.wait(timeout: .now() + 3), .success)

        let answered = DispatchSemaphore(value: 0)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8 * 1024) { data, _, _, _ in
            XCTAssertTrue(String(decoding: data ?? Data(), as: UTF8.self).contains("200"))
            answered.signal()
        }
        XCTAssertEqual(answered.wait(timeout: .now() + 3), .success)

        // Stay silent: the server must hang up on its own.
        let closed = DispatchSemaphore(value: 0)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8 * 1024) { _, _, isComplete, _ in
            if isComplete { closed.signal() }
        }
        XCTAssertEqual(closed.wait(timeout: .now() + 6), .success, "idle socket stayed open")

        // And a fresh connection after that close still serves requests.
        var after = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/")!)
        after.httpMethod = "PROPFIND"
        after.setValue("0", forHTTPHeaderField: "Depth")
        let (_, afterResponse) = try await URLSession.shared.data(for: after)
        XCTAssertEqual((afterResponse as? HTTPURLResponse)?.statusCode, 207)
    }

    /// Exercises concurrent PROPFIND, multi-megabyte chunked GET streaming,
    /// and short idle-close timers together to catch state-dictionary races.
    func testConcurrentPropfindAndLargeStreamWithIdleClose() async throws {
        let payloadSize = 2 * 1024 * 1024
        let stub = try StubPhoneFs(largeSize: payloadSize)
        defer { stub.stop() }

        let server = WebDavServer(fs: PhoneFs(ip: "127.0.0.1", port: Int(stub.port), token: "test-token"),
                                shareName: "OnePlus 8T")
        server.idleTimeout = 0.05
        try server.start()
        defer { server.stop() }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    var propfind = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/OnePlus%208T/")!)
                    propfind.httpMethod = "PROPFIND"
                    propfind.setValue("1", forHTTPHeaderField: "Depth")
                    let (_, resp) = try await URLSession.shared.data(for: propfind)
                    XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 207)
                }
            }
            for _ in 0..<4 {
                group.addTask {
                    let req = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/OnePlus%208T/big.bin")!)
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
                    XCTAssertEqual(data.count, payloadSize)
                }
            }
            try await group.waitForAll()
        }
    }

    /// AppleDouble (`._*`) files written by Finder's `copyfile(3)` stay in memory
    /// on the Mac so xattr copies succeed without polluting `/sdcard`.
    func testAppleDoubleIsEphemeralAndNeverHitsPhone() async throws {
        let stub = try StubPhoneFs()
        defer { stub.stop() }

        let server = WebDavServer(fs: PhoneFs(ip: "127.0.0.1", port: Int(stub.port), token: "test-token"),
                                shareName: "OnePlus 8T")
        try server.start()
        defer { server.stop() }

        let metaURL = URL(string: "http://127.0.0.1:\(server.port)/OnePlus%208T/._SHNC.dmg")!
        var propBefore = URLRequest(url: metaURL)
        propBefore.httpMethod = "PROPFIND"
        let (_, beforeResp) = try await URLSession.shared.data(for: propBefore)
        XCTAssertEqual((beforeResp as? HTTPURLResponse)?.statusCode, 404)

        let payload = Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00])
        var put = URLRequest(url: metaURL)
        put.httpMethod = "PUT"
        put.httpBody = payload
        let (_, putResp) = try await URLSession.shared.upload(for: put, from: payload)
        XCTAssertEqual((putResp as? HTTPURLResponse)?.statusCode, 201)
        XCTAssertEqual(stub.putCount, 0)

        var lock = URLRequest(url: metaURL)
        lock.httpMethod = "LOCK"
        let (_, lockResp) = try await URLSession.shared.data(for: lock)
        XCTAssertEqual((lockResp as? HTTPURLResponse)?.statusCode, 200)

        var propAfter = URLRequest(url: metaURL)
        propAfter.httpMethod = "PROPFIND"
        let (xmlData, afterResp) = try await URLSession.shared.data(for: propAfter)
        XCTAssertEqual((afterResp as? HTTPURLResponse)?.statusCode, 207)
        XCTAssertTrue(String(decoding: xmlData, as: UTF8.self).contains("<D:getcontentlength>\(payload.count)</D:getcontentlength>"))

        let (getData, getResp) = try await URLSession.shared.data(for: URLRequest(url: metaURL))
        XCTAssertEqual((getResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(getData, payload)

        var del = URLRequest(url: metaURL)
        del.httpMethod = "DELETE"
        let (_, delResp) = try await URLSession.shared.data(for: del)
        XCTAssertEqual((delResp as? HTTPURLResponse)?.statusCode, 204)
    }

    /// Streams a chunked PUT across split packet boundaries without truncating.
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

    private func entry(_ name: String, dir: Bool = false, size: Int64 = 10,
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

    func testLocalMacFsJailHiddenAndRoundTrip() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("adbble-macfs-\(UUID().uuidString)")
        let outside = fm.temporaryDirectory.appendingPathComponent("adbble-outside-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: outside) }
        try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("x".utf8).write(to: root.appendingPathComponent(".hidden"))
        try Data("secret".utf8).write(to: outside.appendingPathComponent("s.txt"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: outside)

        let fs = LocalMacFs(scope: .custom, customRoot: root)
        let rootNames = try await fs.list("/").map(\.name)
        // Escape symlink filtered from listings (stat resolves via list).
        XCTAssertEqual(rootNames, ["a.txt", "sub"])

        do {
            _ = try await fs.list("/../")
            XCTFail("traversal must throw")
        } catch FsError.failed(404) {
        }
        do {
            _ = try await fs.list("/escape")
            XCTFail("symlink escape must throw")
        } catch FsError.failed(404) {
        }

        let src = fm.temporaryDirectory.appendingPathComponent("adbble-src-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: src) }
        try Data("world!".utf8).write(to: src)
        try await fs.write("/sub/c.txt", fromFile: src)
        let subNames = try await fs.list("/sub").map(\.name)
        XCTAssertEqual(subNames, ["c.txt"])

        let (stream, _) = try await fs.stream("/a.txt", offset: 1, length: 3)
        var got = Data()
        for try await chunk in stream { got.append(chunk) }
        XCTAssertEqual(String(decoding: got, as: UTF8.self), "ell")

        // Dotfiles unreachable by guessed path: no read, write, or delete.
        do {
            _ = try await fs.stream("/.hidden", offset: 0, length: 1)
            XCTFail("dotfile read must throw")
        } catch FsError.failed(404) {
        }
        do {
            try await fs.write("/.hidden2", fromFile: root.appendingPathComponent("a.txt"))
            XCTFail("dotfile write must throw")
        } catch FsError.failed(404) {
        }
        do {
            try await fs.delete("/.hidden")
            XCTFail("dotfile delete must throw")
        } catch FsError.failed(404) {
        }
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(".hidden").path))

        // Curated roots themselves are not deletable/writable targets.
        let curated = LocalMacFs(scope: .curated)
        do {
            try await curated.delete("/Downloads")
            XCTFail("curated root delete must throw")
        } catch FsError.failed(405) {
        }
    }

    func testMacShareServerAuthReadOnlyAndBlocked() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("adbble-macshare-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: root.appendingPathComponent("hello.txt"))

        let backend = LocalMacFs(scope: .custom, customRoot: root)
        let server = WebDavServer(backend: backend, bindIP: "127.0.0.1", preferredPort: 0, rootName: "Mac")
        let credential = Data("adbble:secret".utf8).base64EncodedString()
        server.requiredAuth = "Basic \(credential)"
        server.isReadOnly = true
        var blocked = false
        server.isBlocked = { blocked }
        try server.start()
        defer { server.stop() }

        func request(_ method: String, path: String, auth: Bool) async throws -> (Data, HTTPURLResponse) {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)\(path)")!)
            req.httpMethod = method
            if auth { req.setValue("Basic \(credential)", forHTTPHeaderField: "Authorization") }
            if method == "PROPFIND" { req.setValue("1", forHTTPHeaderField: "Depth") }
            if method == "PUT" { req.httpBody = Data("x".utf8) }
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw NSError(domain: "MacShareTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "non-HTTP response"])
            }
            return (data, http)
        }

        let (noAuthData, noAuth) = try await request("PROPFIND", path: "/", auth: false)
        XCTAssertEqual(noAuth.statusCode, 401)
        XCTAssertTrue(noAuth.value(forHTTPHeaderField: "WWW-Authenticate")?.contains("Basic") == true)
        _ = noAuthData

        let (xmlData, propfind) = try await request("PROPFIND", path: "/", auth: true)
        XCTAssertEqual(propfind.statusCode, 207)
        XCTAssertTrue(String(decoding: xmlData, as: UTF8.self).contains("hello.txt"))

        let (getData, get) = try await request("GET", path: "/hello.txt", auth: true)
        XCTAssertEqual(get.statusCode, 200)
        XCTAssertEqual(String(decoding: getData, as: UTF8.self), "hello")

        let (_, put) = try await request("PUT", path: "/new.txt", auth: true)
        XCTAssertEqual(put.statusCode, 403)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("new.txt").path))

        blocked = true
        let (_, locked) = try await request("PROPFIND", path: "/", auth: true)
        XCTAssertEqual(locked.statusCode, 403)

        blocked = false
        server.isReadOnly = false
        let (_, dotPut) = try await request("PUT", path: "/.hidden", auth: true)
        XCTAssertEqual(dotPut.statusCode, 404)
    }

    /// Regression (2026-12-14): phone bookmark kept the pre-renewal DHCP
    /// address (192.168.1.21) after the Mac lease became .48, so every
    /// connect failed. A changed LAN IP must rebind the share and re-push
    /// the endpoint; an unchanged IP must do neither (no notification spam
    /// on every BLE reconnect).
    func testMacSharePushAndRebindOnlyWhenLANIPChanges() {
        XCTAssertTrue(AppModel.macShareNeedsPush(host: "192.168.1.48", lastPushedHost: nil))
        XCTAssertTrue(AppModel.macShareNeedsPush(host: "192.168.1.48", lastPushedHost: "192.168.1.21"))
        XCTAssertFalse(AppModel.macShareNeedsPush(host: "192.168.1.48", lastPushedHost: "192.168.1.48"))
        XCTAssertFalse(AppModel.macShareNeedsPush(host: nil, lastPushedHost: nil))

        XCTAssertTrue(AppModel.macShareNeedsRebind(boundIP: "192.168.1.21", currentIP: "192.168.1.48"))
        XCTAssertFalse(AppModel.macShareNeedsRebind(boundIP: "192.168.1.48", currentIP: "192.168.1.48"))
        XCTAssertFalse(AppModel.macShareNeedsRebind(boundIP: "192.168.1.48", currentIP: nil))
    }


    /// Regression: root/child getlastmodified must be identical across
    /// polls. Fresh Date() values sent Material Files into a reload loop.
    func testMacSharePropfindMtimesStableAcrossPolls() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("adbble-mtime-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: root.appendingPathComponent("hello.txt"))

        let backend = LocalMacFs(scope: .custom, customRoot: root)
        let server = WebDavServer(backend: backend, bindIP: "127.0.0.1", preferredPort: 0, rootName: "Mac")
        try server.start()
        defer { server.stop() }

        func propfind() async throws -> String {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/")!)
            req.httpMethod = "PROPFIND"
            req.setValue("1", forHTTPHeaderField: "Depth")
            let (data, _) = try await URLSession.shared.data(for: req)
            return String(decoding: data, as: UTF8.self)
        }
        let first = try await propfind()
        try await Task.sleep(for: .seconds(1.2))
        let second = try await propfind()
        XCTAssertEqual(first, second)
    }
}

/// Minimal stand-in for the phone's `/fs/*` endpoints, one directory deep.
private final class StubPhoneFs {
    private(set) var port: UInt16 = 0
    private(set) var putCount = 0
    private(set) var lastUploadedData = Data()
    private(set) var lastRangeHeader: String?
    private let listener: NWListener
    private let queue = DispatchQueue(label: "stub.phone.fs")
    private let largeSize: Int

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

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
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

    private func respond(_ connection: NWConnection, status: Int, method: String, target: String) {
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
