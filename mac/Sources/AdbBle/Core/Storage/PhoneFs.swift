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
struct FsEntry {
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
    let partSize: Int64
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

    func list(_ path: String) async throws -> [FsEntry] {
        let (code, body) = try await call("GET", "/fs/list", query: [.init(name: "path", value: path)])
        guard code == 200 else { throw FsError.failed(code) }
        return String(decoding: body, as: UTF8.self)
            .split(separator: "\n")
            .compactMap(Self.parseEntry)
    }

    static func parseEntry(_ line: Substring) -> FsEntry? {
        let parts = line.split(separator: "|", omittingEmptySubsequences: false)
        guard let kind = parts.first?.first, let rawName = parts.last,
              let name = rawName.removingPercentEncoding?.replacingOccurrences(of: "+", with: " ")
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
            return FsStat(isDirectory: true, size: 0, partSize: 0)
        }
        guard parts.count >= 4, let size = Int64(parts[1]) else { throw FsError.failed(0) }
        let staged = parts.count >= 5 ? Int64(parts[4]) ?? 0 : 0
        return FsStat(isDirectory: false, size: size, partSize: max(0, staged))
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
            try? FileManager.default.removeItem(at: destination)
            guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                throw FsError.failed(0)
            }
            let handle = try FileHandle(forWritingTo: destination)
            var total: Int64 = 0
            do {
                for try await chunk in stream {
                    try handle.write(contentsOf: chunk)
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
    }

    func delete(_ path: String) async throws {
        let (code, _) = try await call("DELETE", "/fs/raw", query: [.init(name: "path", value: path)])
        guard code == 200 || code == 204 else { throw FsError.failed(code) }
    }

    func makeCollection(_ path: String) async throws {
        let (code, _) = try await call("POST", "/fs/mkdir", query: [.init(name: "path", value: path)])
        guard code == 200 || code == 201 else { throw FsError.failed(code) }
    }

    func move(_ from: String, to: String) async throws {
        let (code, _) = try await call("POST", "/fs/move", query: [
            .init(name: "from", value: from),
            .init(name: "to", value: to),
        ])
        guard code == 200 || code == 201 else { throw FsError.failed(code) }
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
