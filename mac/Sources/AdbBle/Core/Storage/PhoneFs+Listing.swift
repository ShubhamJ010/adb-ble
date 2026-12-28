import Foundation

extension PhoneFs {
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
    func endpoint() -> (ip: String, port: Int, token: String) {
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

        var pending: [(path: String, depth: Int)] = []
        func absorb(_ entries: [FsEntry], dir: String, depth: Int) {
            result.scannedEntries += entries.count
            for entry in entries {
                let path = Self.childPath(dir, entry.name)
                if result.hits.count < query.maxResults, Self.matches(entry, query: query) {
                    result.hits.append(Hit(path: path, name: entry.name,
                                           isDirectory: entry.isDirectory,
                                           size: entry.size, modified: entry.modified))
                }
                if entry.isDirectory, depth < query.maxDepth, !Self.isPruned(path, entry.name, query: query) {
                    pending.append((path: path, depth: depth))
                }
            }
        }

        let rootEntries = try await Self.listWithRetry(query.root, list: list)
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
                                    return (item.path, item.depth, try await Self.listWithRetry(item.path, list: list), nil)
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
    private static func listWithRetry(
        _ path: String,
        list: @escaping (String) async throws -> [FsEntry]
    ) async throws -> [FsEntry] {
        do { return try await list(path) } catch { return try await list(path) }
    }

    private static func isPruned(_ path: String, _ name: String, query: FindQuery) -> Bool {
        guard query.pruneJunk, path != query.root else { return false }
        let relative = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return pruneDirNames.contains(name) || prunePaths.contains(relative)
    }

    private static func matches(_ entry: FsEntry, query: FindQuery) -> Bool {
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
}
