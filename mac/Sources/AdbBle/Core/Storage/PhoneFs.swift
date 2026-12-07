import Foundation

/// One entry of a phone directory listing.
struct FsEntry {
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date
}

enum FsError: LocalizedError {
    case needsPermission
    case unreachable(String)
    case failed(Int)

    var errorDescription: String? {
        switch self {
        case .needsPermission:
            return "Grant “All files access” to ADB BLE on the phone, then mount again"
        case .unreachable(let detail):
            return "Phone file server did not answer — keep the phone on this Wi-Fi (\(detail))"
        case .failed(let code):
            return "Phone storage request failed (HTTP \(code))"
        }
    }
}

/// Client for the phone's `/fs/*` API (ADR-007).
///
/// The phone only speaks plain file verbs; WebDAV lives on this Mac. Every call
/// carries the install token learned over CB04, so a LAN neighbour cannot read
/// `/sdcard`.
final class PhoneFs {
    private(set) var ip: String
    private(set) var port: Int
    private(set) var token: String
    /// Re-wakes the phone's sleeping file server; true once it answers again.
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

    /// The phone rebinds its ephemeral port every time it wakes from idle sleep.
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

    /// Uploads from disk so a large Finder copy never sits in RAM.
    func write(_ path: String, fromFile file: URL) async throws {
        var request = try makeRequest("PUT", "/fs/raw", query: [.init(name: "path", value: path)])
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        try await withWake {
            let (_, response) = try await Self.session.upload(for: request, fromFile: file)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 || code == 201 || code == 204 else { throw FsError.failed(code) }
        }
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
        let uptime: Double?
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

    /// One retry after a wake: stage-1 idle sleep closes the phone's listener.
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
