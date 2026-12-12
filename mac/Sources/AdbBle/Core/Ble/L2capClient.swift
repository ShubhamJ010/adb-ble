import CoreBluetooth
import Foundation

/// Runs a single request/response exchange over a CoreBluetooth `CBL2CAPChannel`.
///
/// Foundation's `CBL2CAPChannel` streams signal readiness asynchronously via
/// `StreamDelegate` and can return `0` or `EAGAIN` when BLE CoC flow-control
/// credits fill up on multi-megabyte payloads. Running on a dedicated `Thread`
/// with a `RunLoop` avoids blocking Swift's cooperative pool and handles
/// backpressure cleanly.
final class L2capSession: NSObject, StreamDelegate, @unchecked Sendable {
    private let input: InputStream
    private let output: OutputStream
    private let requestData: Data
    private let maxResponseBytes: Int
    private let stallTimeout: TimeInterval
    private let completion: ((status: Int, body: Data)?) -> Void

    private var writeOffset = 0
    private var headerBuf = Data()
    private var expectedBodyLen: Int?
    private var responseStatus: Int = 0
    private var responseBody = Data()
    private var lastProgress = Date()
    /// Lock-backed: `cancel()` sets it from the cancellation-handler thread
    /// while the session thread reads it in the pump loop.
    private let finishLock = NSLock()
    private var _finished = false
    private var finished: Bool {
        finishLock.lock()
        defer { finishLock.unlock() }
        return _finished
    }

    private init(
        channel: CBL2CAPChannel,
        requestData: Data,
        maxResponseBytes: Int,
        stallTimeout: TimeInterval,
        completion: @escaping ((status: Int, body: Data)?) -> Void
    ) {
        self.input = channel.inputStream
        self.output = channel.outputStream
        self.requestData = requestData
        self.maxResponseBytes = maxResponseBytes
        self.stallTimeout = stallTimeout
        self.completion = completion
        super.init()
    }

    static func exchange(
        channel: CBL2CAPChannel,
        method: String,
        path: String,
        token: String,
        mime: String? = nil,
        body: Data? = nil,
        maxResponseBytes: Int = 12 * 1024 * 1024,
        stallTimeout: TimeInterval = 20
    ) async -> (status: Int, body: Data)? {
        var lines = ["\(method) \(path)", token]
        if let mime, !mime.isEmpty {
            lines.append(mime)
        }
        guard let headerBytes = lines.joined(separator: "\n").data(using: .utf8) else { return nil }

        var payload = Data(capacity: 4 + headerBytes.count + (body.map { 4 + $0.count } ?? 0))
        var hLen = UInt32(headerBytes.count).bigEndian
        payload.append(Data(bytes: &hLen, count: 4))
        payload.append(headerBytes)
        if method == "POST" {
            let bodyData = body ?? Data()
            var bLen = UInt32(bodyData.count).bigEndian
            payload.append(Data(bytes: &bLen, count: 4))
            payload.append(bodyData)
        }

        let box = SessionBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let session = L2capSession(
                    channel: channel,
                    requestData: payload,
                    maxResponseBytes: maxResponseBytes,
                    stallTimeout: stallTimeout
                ) { result in
                    cont.resume(returning: result)
                }
                box.set(session)
                if Task.isCancelled {
                    session.cancel()
                    return
                }
                let thread = Thread {
                    session.runLoopMain()
                }
                thread.name = "AdbBle.L2capSession"
                thread.qualityOfService = .utility
                thread.start()
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// Bridges task cancellation to the session, including cancellation that
    /// lands before the continuation body installs the session.
    private final class SessionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var session: L2capSession?
        private var cancelled = false

        func set(_ session: L2capSession) {
            lock.lock()
            self.session = session
            let wasCancelled = cancelled
            lock.unlock()
            if wasCancelled { session.cancel() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let session = self.session
            lock.unlock()
            session?.cancel()
        }
    }

    private func runLoopMain() {
        let rl = RunLoop.current
        input.delegate = self
        output.delegate = self
        input.schedule(in: rl, forMode: .default)
        output.schedule(in: rl, forMode: .default)
        input.open()
        output.open()

        while !finished {
            pumpIO()
            if finished { break }
            if Date().timeIntervalSince(lastProgress) > stallTimeout {
                finish(with: nil)
                break
            }
            rl.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }

        input.delegate = nil
        output.delegate = nil
        input.remove(from: rl, forMode: .default)
        output.remove(from: rl, forMode: .default)
        input.close()
        output.close()
    }

    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        guard !finished else { return }
        if eventCode.contains(.errorOccurred) {
            finish(with: nil)
            return
        }
        pumpIO()
    }

    private func pumpIO() {
        guard !finished else { return }

        if writeOffset < requestData.count {
            if output.streamStatus == .error || output.streamStatus == .closed {
                finish(with: nil)
                return
            }
            if output.hasSpaceAvailable {
                requestData.withUnsafeBytes { raw in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    // `finished` (set by cancel()) must stop the pump too:
                    // resuming the caller alone left it writing the full
                    // request onto the abandoned channel.
                    while writeOffset < requestData.count && output.hasSpaceAvailable && !finished {
                        let chunk = min(16384, requestData.count - writeOffset)
                        let n = output.write(base.advanced(by: writeOffset), maxLength: chunk)
                        if n > 0 {
                            writeOffset += n
                            lastProgress = Date()
                        } else if n == 0 || isTransientStreamError(output.streamError) {
                            break
                        } else {
                            finish(with: nil)
                            return
                        }
                    }
                }
            }
            if writeOffset < requestData.count { return }
        }

        if input.streamStatus == .error {
            finish(with: nil)
            return
        }

        while !finished && input.hasBytesAvailable {
            if expectedBodyLen == nil {
                var buf = [UInt8](repeating: 0, count: 6 - headerBuf.count)
                let n = input.read(&buf, maxLength: buf.count)
                if n > 0 {
                    headerBuf.append(buf, count: n)
                    lastProgress = Date()
                    if headerBuf.count == 6 {
                        responseStatus = Int(headerBuf[0]) << 8 | Int(headerBuf[1])
                        let len = Int(
                            UInt32(headerBuf[2]) << 24
                            | UInt32(headerBuf[3]) << 16
                            | UInt32(headerBuf[4]) << 8
                            | UInt32(headerBuf[5])
                        )
                        if len < 0 || len > maxResponseBytes {
                            finish(with: nil)
                            return
                        }
                        expectedBodyLen = len
                        if len == 0 {
                            finish(with: (responseStatus, Data()))
                            return
                        }
                        responseBody.reserveCapacity(len)
                    }
                } else if n == 0 {
                    if input.streamStatus == .atEnd { finish(with: nil) }
                    return
                } else if !isTransientStreamError(input.streamError) {
                    finish(with: nil)
                    return
                } else {
                    return
                }
            } else if let targetLen = expectedBodyLen {
                let remaining = targetLen - responseBody.count
                if remaining <= 0 {
                    finish(with: (responseStatus, responseBody))
                    return
                }
                var buf = [UInt8](repeating: 0, count: min(remaining, 16384))
                let n = input.read(&buf, maxLength: buf.count)
                if n > 0 {
                    responseBody.append(buf, count: n)
                    lastProgress = Date()
                    if responseBody.count == targetLen {
                        finish(with: (responseStatus, responseBody))
                        return
                    }
                } else if n == 0 {
                    if input.streamStatus == .atEnd { finish(with: nil) }
                    return
                } else if !isTransientStreamError(input.streamError) {
                    finish(with: nil)
                    return
                } else {
                    return
                }
            }
        }

        if !finished && input.streamStatus == .atEnd {
            if let targetLen = expectedBodyLen, responseBody.count == targetLen {
                finish(with: (responseStatus, responseBody))
            } else {
                finish(with: nil)
            }
        }
    }

    private func isTransientStreamError(_ error: Error?) -> Bool {
        guard let ns = error as NSError? else { return false }
        return ns.domain == NSPOSIXErrorDomain
            && (ns.code == Int(EAGAIN) || ns.code == Int(EWOULDBLOCK))
    }

    func cancel() {
        finish(with: nil)
    }

    private func finish(with result: (status: Int, body: Data)?) {
        finishLock.lock()
        if _finished {
            finishLock.unlock()
            return
        }
        _finished = true
        finishLock.unlock()
        completion(result)
    }
}
