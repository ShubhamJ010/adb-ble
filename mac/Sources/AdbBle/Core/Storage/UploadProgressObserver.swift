import Foundation

final class UploadProgressObserver: NSObject, URLSessionTaskDelegate {
    let base: Int64
    let onProgress: (Int64) -> Void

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
