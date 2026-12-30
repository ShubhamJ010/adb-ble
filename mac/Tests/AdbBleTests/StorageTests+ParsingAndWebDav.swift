import Foundation
import Network
import XCTest
@testable import AdbBle

extension StorageTests {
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
            TransferStore.batchFolderName(now: date, words: ("calm", "heron")),
            "calm_heron_20261208_143005"
        )
        XCTAssertEqual(TransferStore.pillTitle(forBatch: "calm_heron_20261208_143005"), "calm_heron")
        XCTAssertEqual(TransferStore.pillTitle(forBatch: "holiday.mov"), "holiday.mov")

        // Generated names stay lowercase snake_case with no spaces or punctuation.
        let generated = TransferStore.batchFolderName(now: date)
        XCTAssertEqual(generated, generated.lowercased())
        XCTAssertNil(generated.rangeOfCharacter(from: CharacterSet(charactersIn: " .-:/")))
        XCTAssertEqual(generated.split(separator: "_").count, 4)
        XCTAssertEqual(TransferStore.safeFileName("a/b.txt"), "b.txt")
        XCTAssertEqual(TransferStore.safeFileName(""), "shared_file")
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
}
