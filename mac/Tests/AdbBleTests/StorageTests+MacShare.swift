import Foundation
import Network
import XCTest
@testable import AdbBle

extension StorageTests {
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
        XCTAssertTrue(MacShareStore.macShareNeedsPush(host: "192.168.1.48", lastPushedHost: nil))
        XCTAssertTrue(MacShareStore.macShareNeedsPush(host: "192.168.1.48", lastPushedHost: "192.168.1.21"))
        XCTAssertFalse(MacShareStore.macShareNeedsPush(host: "192.168.1.48", lastPushedHost: "192.168.1.48"))
        XCTAssertFalse(MacShareStore.macShareNeedsPush(host: nil, lastPushedHost: nil))

        XCTAssertTrue(MacShareStore.macShareNeedsRebind(boundIP: "192.168.1.21", currentIP: "192.168.1.48"))
        XCTAssertFalse(MacShareStore.macShareNeedsRebind(boundIP: "192.168.1.48", currentIP: "192.168.1.48"))
        XCTAssertFalse(MacShareStore.macShareNeedsRebind(boundIP: "192.168.1.48", currentIP: nil))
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
