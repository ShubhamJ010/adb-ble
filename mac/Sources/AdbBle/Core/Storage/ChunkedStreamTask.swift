import Foundation

/// One file waiting in the Android's Share slot (ADR-008).
final class ChunkedStreamTask: NSObject, URLSessionDataDelegate {
    static let highWaterBytes = 512 * 1024
    static let lowWaterBytes = 128 * 1024

    let lock = NSLock()
    var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    var session: URLSession?
    var task: URLSessionDataTask?
    var bufferedBytes = 0
    var suspended = false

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

    func attachStream(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
        continuation.onTermination = { [weak self] _ in
            self?.cancel()
        }
    }

    func attachTask(session: URLSession, task: URLSessionDataTask) {
        lock.lock()
        self.session = session
        self.task = task
        lock.unlock()
    }

    func attachResponse(_ cont: CheckedContinuation<HTTPURLResponse, Error>) {
        lock.lock()
        responseContinuation = cont
        lock.unlock()
    }

    func cancel() {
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

    func noteConsumed(_ bytes: Int) {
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
