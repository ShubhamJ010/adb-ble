import Foundation

extension PhoneFs {
    static func resumeTail(of file: URL, offset: Int64) throws -> URL {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("adbble-resume-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw FsError.failed(0)
        }
        let input = try FileHandle(forReadingFrom: file)
        let output = try FileHandle(forWritingTo: destination)
        defer {
            try? input.close()
            try? output.close()
        }
        try input.seek(toOffset: UInt64(offset))
        let descriptor = output.fileDescriptor
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let count = Darwin.write(descriptor, base.advanced(by: written), raw.count - written)
                    if count <= 0 { return }
                    written += count
                }
            }
        }
        return destination
    }

    /// Files the Android is holding for this Mac, from `GET /share`.
    func shareManifest() async throws -> ShareManifest {
        let (code, body) = try await call("GET", "/share", query: [])
        guard code == 200 else { throw FsError.failed(code) }
        return try JSONDecoder().decode(ShareManifest.self, from: body)
    }

    /// Streams one shared file straight to disk; a 256 MB share never sits in RAM.
    func downloadShare(
        _ id: String,
        to destination: URL,
        onProgress: ((Int64) -> Void)? = nil
    ) async throws -> Int64 {
        let request = try makeRequest("GET", "/share/\(id)", query: [])
        return try await withWake {
            let (stream, response) = try await ChunkedStreamTask.start(
                request: request,
                configuration: Self.session.configuration
            )
            guard response.statusCode == 200 else { throw FsError.failed(response.statusCode) }
            return try await Self.writeStream(stream, to: destination, onProgress: onProgress)
        }
    }

    /// Streams network chunks straight to a dest file via `write(2)` (never
    /// `FileHandle.write(contentsOf:)`, which retains each slice's backing
    /// store). A failed transfer deletes the partial dest. Shared by
    /// `downloadShare` and `download`.
    static func writeStream(
        _ stream: AsyncThrowingStream<Data, Error>,
        to destination: URL,
        onProgress: ((Int64) -> Void)? = nil
    ) async throws -> Int64 {
        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw FsError.failed(0)
        }
        let handle = try FileHandle(forWritingTo: destination)
        let descriptor = handle.fileDescriptor
        var total: Int64 = 0
        do {
            for try await chunk in stream {
                var failure = false
                chunk.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var written = 0
                    while written < raw.count {
                        let count = Darwin.write(descriptor, base.advanced(by: written), raw.count - written)
                        if count <= 0 { failure = true; return }
                        written += count
                    }
                }
                if failure { throw FsError.failed(0) }
                total += Int64(chunk.count)
                onProgress?(total)
            }
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return total
    }

    /// Streams one phone file (`GET /fs/raw` via `stream`) straight to a
    /// local dest file for an arbitrary path (the CLI `files.download`
    /// verb), sharing `writeStream` with `downloadShare`.
    func download(_ path: String, to destination: URL) async throws -> Int64 {
        let stat = try await stat(path)
        guard !stat.isDirectory else { throw FsError.failed(400) }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        return try await withWake {
            if stat.size == 0 {
                try? FileManager.default.removeItem(at: destination)
                guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                    throw FsError.failed(0)
                }
                return Int64(0)
            }
            let (stream, response) = try await stream(path, offset: 0, length: stat.size)
            guard response.statusCode == 200 || response.statusCode == 206 else {
                throw FsError.failed(response.statusCode)
            }
            return try await Self.writeStream(stream, to: destination)
        }
    }

    /// Drops one share on the phone, used by the pill's Reject action.
    func deleteShare(_ id: String) async throws {
        let (code, _) = try await call("DELETE", "/share/\(id)", query: [])
        guard code == 200 || code == 204 else { throw FsError.failed(code) }
    }

    /// Creates a directory, treating "already exists" as success (folder share).
    func ensureCollection(_ path: String) async throws {
        let (code, _) = try await call("POST", "/fs/mkdir", query: [.init(name: "path", value: path)])
        guard code == 200 || code == 201 || code == 405 else { throw FsError.failed(code) }
        listingCache.invalidate(path)
    }

    func delete(_ path: String) async throws {
        let (code, _) = try await call("DELETE", "/fs/raw", query: [.init(name: "path", value: path)])
        guard code == 200 || code == 204 else { throw FsError.failed(code) }
        listingCache.invalidate(path)
    }

    func makeCollection(_ path: String) async throws {
        let (code, _) = try await call("POST", "/fs/mkdir", query: [.init(name: "path", value: path)])
        guard code == 200 || code == 201 else { throw FsError.failed(code) }
        listingCache.invalidate(path)
    }

    func move(_ from: String, to: String) async throws {
        let (code, _) = try await call("POST", "/fs/move", query: [
            .init(name: "from", value: from),
            .init(name: "to", value: to),
        ])
        guard code == 200 || code == 201 else { throw FsError.failed(code) }
        listingCache.invalidate(from)
        listingCache.invalidate(to)
    }

    // MARK: - Device facts

    /// Capacity and hardware facts for the storage card (`/dev/info`).
    struct DeviceInfo: Decodable, Equatable {
        let model: String?
        let brand: String?
        let os: String?
        let sdk: Int?
        let abi: String?
        let cores: Int?
        let ram: Int64?
        let ramFree: Int64?
        let total: Int64?
        let free: Int64?

        /// RAM in use, so the card can say more than a raw total.
        var ramUsed: Int64? {
            guard let ram, let ramFree else { return nil }
            return max(0, ram - ramFree)
        }

        /// Fraction of `/sdcard` already full, 0…1.
        var usedFraction: Double? {
            guard let total, total > 0, let free else { return nil }
            return min(1, max(0, Double(total - free) / Double(total)))
        }
    }

    func deviceInfo() async throws -> DeviceInfo {
        let (code, body) = try await call("GET", "/dev/info", query: [])
        guard code == 200 else { throw FsError.failed(code) }
        return try JSONDecoder().decode(DeviceInfo.self, from: body)
    }

    // MARK: - Plumbing

    func call(_ method: String, _ path: String, query: [URLQueryItem]) async throws -> (Int, Data) {
        let request = try makeRequest(method, path, query: query)
        return try await withWake {
            let (body, response) = try await Self.session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 403 { throw FsError.needsPermission }
            return (code, body)
        }
    }

    /// One retry after a wake: stage-1 idle sleep closes the Android's listener.
    func withWake<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let error as FsError {
            throw error
        } catch {
            guard let onWake, await onWake() else {
                throw FsError.unreachable(error.localizedDescription)
            }
            return try await work()
        }
    }

    func makeRequest(_ method: String, _ path: String, query: [URLQueryItem]) throws -> URLRequest {
        let endpoint = endpoint()
        var components = URLComponents()
        components.scheme = "http"
        components.host = endpoint.ip
        components.port = endpoint.port
        components.path = path
        components.queryItems = query
        guard let url = components.url else { throw FsError.failed(0) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(endpoint.token, forHTTPHeaderField: "X-Phone-Token")
        return request
    }
}
