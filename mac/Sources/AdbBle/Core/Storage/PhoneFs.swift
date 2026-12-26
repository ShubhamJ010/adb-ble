import Foundation

/// One file waiting in the Android's Share slot (ADR-008).
struct PhoneShare: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let size: Int64
    let mime: String
}

/// The phone's single Share Sheet slot. `batch` is the human-readable folder
/// name the two sides share for multi-item sends; `live` says the Mac link was
/// up when the batch landed, which is what lets the Mac auto-accept it.
struct ShareManifest: Decodable {
    let batch: String?
    let live: Bool?
    let items: [PhoneShare]

    var isLive: Bool { live ?? false }
}

/// One entry of a Android directory listing.
struct FsEntry: Sendable {
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date
}

/// One path on the Android: its size, plus how many bytes already sit in its
/// resumable `.part` file, so an interrupted upload continues from byte N.
struct FsStat {
    let isDirectory: Bool
    let size: Int64
    let modified: Date
    let partSize: Int64
}

/// Short-TTL directory-listing cache (default 5 min ≈ the phone FsServer idle
/// window). One lock guards every access: `WebDavServer` queues and the main
/// actor both list through the same `PhoneFs`. Errors are never cached, and
/// writes invalidate the touched path's parent listing (see `invalidate`).
final class FsListingCache {
    private var store: [String: (expiry: Date, entries: [FsEntry])] = [:]
    private let lock = NSLock()
    let ttl: TimeInterval

    init(ttl: TimeInterval = 300) { self.ttl = ttl }

    func entries(for path: String, now: Date = Date()) -> [FsEntry]? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = store[path], hit.expiry > now else { return nil }
        return hit.entries
    }

    func store(_ entries: [FsEntry], for path: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        store[path] = (expiry: now.addingTimeInterval(ttl), entries: entries)
    }

    /// Drops `path` and its parent directory: a create/delete/rename in a
    /// folder changes the parent's listing, not just the child's.
    func invalidate(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        store.removeValue(forKey: path)
        let parent = (path as NSString).deletingLastPathComponent
        store.removeValue(forKey: parent.isEmpty ? "/" : parent)
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        store.removeAll()
    }
}


enum FsError: LocalizedError {
    case needsPermission
    case unreachable(String)
    case failed(Int)

    var errorDescription: String? {
        switch self {
        case .needsPermission:
            return "Grant “All files access” to ADB BLE on the Android, then mount again"
        case .unreachable(let detail):
            return "Android file server did not answer — keep the Android on this Wi-Fi (\(detail))"
        case .failed(let code):
            return "Android storage request failed (HTTP \(code))"
        }
    }
}

/// Client for the Android's `/fs/*` API (ADR-007).
///
/// The Android only speaks plain file verbs; WebDAV lives on this Mac. Every call
/// carries the install token learned over CB04, so a LAN neighbour cannot read
/// `/sdcard`.
final class PhoneFs {
    private(set) var ip: String
    private(set) var port: Int
    private(set) var token: String
    /// Listing cache shared by WebDAV browsing and agent `files.*` walks.
    /// Repeated semantic searches seconds apart hit this, not the phone.
    let listingCache = FsListingCache()
    /// Re-wakes the Android's sleeping file server; true once it answers again.
    var onWake: (() async -> Bool)?
    /// `retarget` runs on the wake path while a retried request is already
    /// building its URL on a WebDAV queue.
    private let endpointLock = NSLock()

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    init(ip: String, port: Int, token: String) {
        self.ip = ip
        self.port = port
        self.token = token
    }

    /// The Android rebinds its ephemeral port every time it wakes from idle sleep.
    func retarget(ip: String, port: Int, token: String) {
        endpointLock.lock()
        defer { endpointLock.unlock() }
        self.ip = ip
        self.port = port
        if !token.isEmpty {
            self.token = token
        }
    }

    /// One consistent (host, port, token) triple for a request. Retargeting on
    /// the wake path must never pair a new port with the old host mid-URL.
    private func endpoint() -> (ip: String, port: Int, token: String) {
        endpointLock.lock()
        defer { endpointLock.unlock() }
        return (ip, port, token)
    }

    // MARK: - Listing

    func list(_ path: String, useCache: Bool = true) async throws -> [FsEntry] {
        if useCache, let hit = listingCache.entries(for: path) { return hit }
        let (code, body) = try await call("GET", "/fs/list", query: [.init(name: "path", value: path)])
        guard code == 200 else { throw FsError.failed(code) }
        let entries = String(decoding: body, as: UTF8.self)
            .split(separator: "\n")
            .compactMap(Self.parseEntry)
        listingCache.store(entries, for: path)
        return entries
    }

    static func parseEntry(_ line: Substring) -> FsEntry? {
        let parts = line.split(separator: "|", omittingEmptySubsequences: false)
        guard let kind = parts.first?.first, let rawName = parts.last,
              // Android uses URLEncoder (space -> '+', literal '+' -> '%2B'),
              // so '+' must become space before percent-decoding.
              let name = rawName.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
        else { return nil }
        switch kind {
        case "d":
            guard parts.count == 3, let mtime = Double(parts[1]) else { return nil }
            return FsEntry(name: name, isDirectory: true, size: 0,
                           modified: Date(timeIntervalSince1970: mtime / 1000))
        case "f":
            guard parts.count == 4, let size = Int64(parts[1]), let mtime = Double(parts[2]) else { return nil }
            return FsEntry(name: name, isDirectory: false, size: size,
                           modified: Date(timeIntervalSince1970: mtime / 1000))
        default:
            return nil
        }
    }

    /// Joins a directory and entry name into a phone path. The one join used
    /// by the find walk and the CLI listing handler.
    static func childPath(_ dir: String, _ name: String) -> String {
        (dir == "/" || dir.isEmpty) ? "/\(name)" : "\(dir)/\(name)"
    }

    /// Size and staged `.part` bytes for one path (`GET /fs/stat`).
    func stat(_ path: String) async throws -> FsStat {
        let (code, body) = try await call("GET", "/fs/stat", query: [.init(name: "path", value: path)])
        guard code == 200 else { throw FsError.failed(code) }
        guard let line = String(decoding: body, as: UTF8.self).split(separator: "\n").first else {
            throw FsError.failed(0)
        }
        return try Self.parseStat(line)
    }

    /// `f|size|mtime|name|part` for a file, `d|mtime|name` for a directory.
    static func parseStat(_ line: Substring) throws -> FsStat {
        let parts = line.split(separator: "|", omittingEmptySubsequences: false)
        guard let kind = parts.first?.first else { throw FsError.failed(0) }
        if kind == "d" {
            let mtime = parts.count >= 2 ? Double(parts[1]) ?? 0 : 0
            return FsStat(isDirectory: true, size: 0,
                          modified: Date(timeIntervalSince1970: mtime / 1000), partSize: 0)
        }
        guard parts.count >= 4, let size = Int64(parts[1]) else { throw FsError.failed(0) }
        let mtime = Double(parts[2]) ?? 0
        let staged = parts.count >= 5 ? Int64(parts[4]) ?? 0 : 0
        return FsStat(isDirectory: false, size: size,
                      modified: Date(timeIntervalSince1970: mtime / 1000),
                      partSize: max(0, staged))
    }

    // MARK: - Find (agent `files.find` walk)

    /// One matched path from a find walk.
    struct Hit: Sendable {
        let path: String
        let name: String
        let isDirectory: Bool
        let size: Int64
        let modified: Date
    }

    /// Bounded recursive search over `list`. Defaults keep the walk short:
    /// targeted depth/results/time caps, junk-tree pruning, early exit.
    struct FindQuery {
        var root = "/"
        var pattern: String? = nil
        /// Lowercased extensions without dot; non-empty restricts to files.
        var extensions: [String] = []
        /// nil = any, true = directories only, false = files only.
        var wantDirectory: Bool? = nil
        var minSize: Int64? = nil
        var modifiedAfter: Date? = nil
        var maxDepth = 4
        var maxResults = 50
        var timeout: TimeInterval = 15
        var useCache = true
        var pruneJunk = true
    }

    struct FindResult {
        var hits: [Hit] = []
        var scannedDirs = 0
        var scannedEntries = 0
        var truncated = false
        var errors: [String] = []
        var elapsed: TimeInterval = 0
    }

    /// Directory names never descended into (unless explicitly rooted there).
    static let pruneDirNames: Set<String> = [".trash", ".cache"]
    /// `/sdcard`-relative paths never descended into by default.
    static let prunePaths: Set<String> = ["Android/data", "Android/obb"]
    /// Phone `FsServer` pool is 4 threads; walking wider only queues there.
    static let findConcurrency = 4

    func find(_ query: FindQuery) async throws -> FindResult {
        try await Self.walk(query: query) { path in
            try await self.list(path, useCache: query.useCache)
        }
    }

    /// Level-order walk. The root lists sequentially first (one wake, fails
    /// fast on a missing root); deeper levels fan out in chunks of
    /// `findConcurrency`. A failing subdir is recorded in `errors` and the
    /// walk continues — never read as an empty directory.
    static func walk(
        query: FindQuery,
        list: @escaping (String) async throws -> [FsEntry]
    ) async throws -> FindResult {
        let started = Date()
        let deadline = started.addingTimeInterval(query.timeout)
        var result = FindResult()

        func listWithRetry(_ path: String) async throws -> [FsEntry] {
            do { return try await list(path) } catch { return try await list(path) }
        }
        func isPruned(_ path: String, _ name: String) -> Bool {
            guard query.pruneJunk, path != query.root else { return false }
            let relative = path.hasPrefix("/") ? String(path.dropFirst()) : path
            return pruneDirNames.contains(name) || prunePaths.contains(relative)
        }
        func matches(_ entry: FsEntry) -> Bool {
            if let pattern = query.pattern, !pattern.isEmpty,
               entry.name.range(of: pattern, options: .caseInsensitive) == nil { return false }
            if let want = query.wantDirectory, entry.isDirectory != want { return false }
            if !query.extensions.isEmpty {
                guard !entry.isDirectory else { return false }
                let ext = (entry.name as NSString).pathExtension.lowercased()
                guard query.extensions.contains(ext) else { return false }
            }
            if let minSize = query.minSize, entry.isDirectory || entry.size < minSize { return false }
            if let after = query.modifiedAfter, entry.modified < after { return false }
            return true
        }
        var pending: [(path: String, depth: Int)] = []
        func absorb(_ entries: [FsEntry], dir: String, depth: Int) {
            result.scannedEntries += entries.count
            for entry in entries {
                let path = Self.childPath(dir, entry.name)
                if result.hits.count < query.maxResults, matches(entry) {
                    result.hits.append(Hit(path: path, name: entry.name,
                                           isDirectory: entry.isDirectory,
                                           size: entry.size, modified: entry.modified))
                }
                if entry.isDirectory, depth < query.maxDepth, !isPruned(path, entry.name) {
                    pending.append((path: path, depth: depth))
                }
            }
        }

        let rootEntries = try await listWithRetry(query.root)
        result.scannedDirs += 1
        absorb(rootEntries, dir: query.root, depth: 1)

        outer: while !pending.isEmpty {
            if result.hits.count >= query.maxResults || Date() >= deadline {
                result.truncated = true
                break
            }
            let level = pending
            pending = []
            for chunkStart in stride(from: 0, to: level.count, by: findConcurrency) {
                if result.hits.count >= query.maxResults || Date() >= deadline {
                    result.truncated = true
                    break outer
                }
                let chunk = Array(level[chunkStart..<min(chunkStart + findConcurrency, level.count)])
                let listed: [(path: String, depth: Int, entries: [FsEntry]?, error: String?)] =
                    await withTaskGroup(of: (String, Int, [FsEntry]?, String?).self) { group in
                        for item in chunk {
                            group.addTask {
                                do {
                                    return (item.path, item.depth, try await listWithRetry(item.path), nil)
                                } catch {
                                    return (item.path, item.depth, nil, error.localizedDescription)
                                }
                            }
                        }
                        var out: [(String, Int, [FsEntry]?, String?)] = []
                        for await item in group { out.append(item) }
                        return out
                    }
                for (path, depth, entries, error) in listed {
                    if let error {
                        result.errors.append("\(path): \(error)")
                        result.truncated = true
                        continue
                    }
                    result.scannedDirs += 1
                    absorb(entries ?? [], dir: path, depth: depth + 1)
                }
            }
        }
        if !pending.isEmpty { result.truncated = true }

        result.hits.sort { $0.path < $1.path }
        if result.hits.count > query.maxResults {
            result.hits = Array(result.hits.prefix(query.maxResults))
            result.truncated = true
        }
        result.elapsed = Date().timeIntervalSince(started)
        return result
    }

    // MARK: - Content

    /// Byte window of one file, delivered in network-sized `Data` chunks rather
    /// than per-byte async iteration so large Finder copies stay low-CPU.
    func stream(_ path: String, offset: Int64, length: Int64) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        var request = try makeRequest("GET", "/fs/raw", query: [.init(name: "path", value: path)])
        request.setValue("bytes=\(offset)-\(offset + length - 1)", forHTTPHeaderField: "Range")
        return try await withWake {
            try await ChunkedStreamTask.start(request: request, configuration: Self.session.configuration)
        }
    }

    /// Uploads from disk so a large Finder copy never sits in RAM. `share` marks
    /// an app-to-app send, so the phone banners the finished files (ADR-008)
    /// instead of every Finder copy into the mount.
    ///
    /// `resumeFrom` continues a dropped upload: the phone keeps its `.part`
    /// bytes, this sends only the tail with `Range: bytes=N-`, and progress
    /// counts from zero over the whole file.
    func write(
        _ path: String,
        fromFile file: URL,
        share: Bool = false,
        resumeFrom offset: Int64 = 0,
        onProgress: ((Int64) -> Void)? = nil
    ) async throws {
        let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let start = min(max(0, offset), size)
        var request = try makeRequest("PUT", "/fs/raw", query: [.init(name: "path", value: path)])
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if share {
            request.setValue("1", forHTTPHeaderField: "X-AdbBle-Share")
        }
        if start > 0 {
            request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
        }
        let observer = onProgress.map { UploadProgressObserver(base: start, onProgress: $0) }
        try await withWake {
            onProgress?(start)
            var tail: URL?
            defer {
                if let tail { try? FileManager.default.removeItem(at: tail) }
            }
            let response: URLResponse
            if start > 0, start < size {
                // Only the tail goes over Wi-Fi. The staged copy is bounded by
                // what is left and removed as soon as the PUT settles.
                let slice = try Self.resumeTail(of: file, offset: start)
                tail = slice
                (_, response) = try await Self.session.upload(
                    for: request,
                    fromFile: slice,
                    delegate: observer
                )
            } else if start > 0 {
                // The phone already holds every byte; nothing left to send.
                (_, response) = try await Self.session.upload(
                    for: request,
                    from: Data(),
                    delegate: observer
                )
            } else {
                (_, response) = try await Self.session.upload(
                    for: request,
                    fromFile: file,
                    delegate: observer
                )
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 || code == 201 || code == 204 else { throw FsError.failed(code) }
            onProgress?(size)
            listingCache.invalidate(path)
        }
    }

    /// Copies the bytes after `offset` to a temp file so URLSession can PUT only
    /// the remainder. `write(2)` keeps the receive buffer as the only copy.
    private static func resumeTail(of file: URL, offset: Int64) throws -> URL {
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
    private static func writeStream(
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

    private func call(_ method: String, _ path: String, query: [URLQueryItem]) async throws -> (Int, Data) {
        let request = try makeRequest(method, path, query: query)
        return try await withWake {
            let (body, response) = try await Self.session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 403 { throw FsError.needsPermission }
            return (code, body)
        }
    }

    /// One retry after a wake: stage-1 idle sleep closes the Android's listener.
    private func withWake<T>(_ work: () async throws -> T) async throws -> T {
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

    private func makeRequest(_ method: String, _ path: String, query: [URLQueryItem]) throws -> URLRequest {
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

/// Reports bytes written for `PUT /fs/raw`, so the transfer pill can advance
/// while the body streams from disk. `base` is the byte a resumed upload starts
/// at, so the pill counts the whole file, not just the tail.
private final class UploadProgressObserver: NSObject, URLSessionTaskDelegate {
    private let base: Int64
    private let onProgress: (Int64) -> Void

    init(base: Int64 = 0, onProgress: @escaping (Int64) -> Void) {
        self.base = base
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onProgress(base + totalBytesSent)
    }
}

/// Streams a `URLSessionDataTask` as bounded `Data` chunks with HTTP response
/// headers resolved up front so `PhoneFs.withWake` can retry before streaming.
private final class ChunkedStreamTask: NSObject, URLSessionDataDelegate {
    private static let highWaterBytes = 512 * 1024
    private static let lowWaterBytes = 128 * 1024

    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var bufferedBytes = 0
    private var suspended = false

    static func start(
        request: URLRequest,
        configuration: URLSessionConfiguration
    ) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        let delegate = ChunkedStreamTask()
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            delegate.attachStream(continuation)
        }
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        delegate.attachTask(session: session, task: task)

        let response: HTTPURLResponse = try await withCheckedThrowingContinuation { cont in
            delegate.attachResponse(cont)
            task.resume()
        }
        return (stream, response)
    }

    private func attachStream(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
        continuation.onTermination = { [weak self] _ in
            self?.cancel()
        }
    }

    private func attachTask(session: URLSession, task: URLSessionDataTask) {
        lock.lock()
        self.session = session
        self.task = task
        lock.unlock()
    }

    private func attachResponse(_ cont: CheckedContinuation<HTTPURLResponse, Error>) {
        lock.lock()
        responseContinuation = cont
        lock.unlock()
    }

    private func cancel() {
        lock.lock()
        let task = self.task
        let session = self.session
        self.task = nil
        self.session = nil
        self.continuation = nil
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        let cont = responseContinuation
        responseContinuation = nil
        lock.unlock()
        cont?.resume(returning: response as? HTTPURLResponse ?? HTTPURLResponse())
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let cont = continuation
        bufferedBytes += data.count
        let shouldSuspend = !suspended && bufferedBytes >= Self.highWaterBytes
        if shouldSuspend { suspended = true }
        lock.unlock()

        if shouldSuspend { dataTask.suspend() }
        let chunkSize = data.count
        let result = cont?.yield(data)
        if case .terminated = result {
            cancel()
            return
        }
        // AsyncThrowingStream doesn't report exact consumption per yield; track
        // in-flight window coarsely via async drain tick on task resume below.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.noteConsumed(chunkSize)
        }
    }

    private func noteConsumed(_ bytes: Int) {
        lock.lock()
        bufferedBytes = max(0, bufferedBytes - bytes)
        let shouldResume = suspended && bufferedBytes <= Self.lowWaterBytes
        let taskToResume = shouldResume ? task : nil
        if shouldResume { suspended = false }
        lock.unlock()
        taskToResume?.resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let respCont = responseContinuation
        responseContinuation = nil
        let streamCont = continuation
        continuation = nil
        self.task = nil
        let sess = self.session
        self.session = nil
        lock.unlock()

        if let error {
            respCont?.resume(throwing: error)
            streamCont?.finish(throwing: error)
        } else {
            respCont?.resume(returning: HTTPURLResponse())
            streamCont?.finish()
        }
        sess?.finishTasksAndInvalidate()
    }
}
