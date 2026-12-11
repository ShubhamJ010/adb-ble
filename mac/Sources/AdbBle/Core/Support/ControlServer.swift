import AdbBleControl
import Darwin
import Foundation

/// Local Unix domain socket server (`~/Library/Application Support/AdbBle/control.sock`)
/// allowing same-UID AI agents and CLI tools to invoke typed `AppModel` actions.
final class ControlServer: @unchecked Sendable {
    typealias Handler = @Sendable (ControlRequest, String) async -> ControlResponse

    /// Identity of the socket file this instance bound, captured by statting
    /// the path right after bind. Darwin reports unrelated inode/dev for
    /// `fstat` on a socket fd, so identity must come from the path, not the fd.
    private struct BoundIdentity: Equatable {
        var ino: ino_t
        var dev: dev_t
    }

    private let queue = DispatchQueue(label: "in.sj010.adbble.controlserver", qos: .userInitiated)
    private let handler: Handler
    private var listenFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var boundIdentity: BoundIdentity?

    private(set) var isRunning = false

    init(handler: @escaping Handler) {
        self.handler = handler
        // A peer that connects and closes before our reply (health-check
        // probes, impatient CLI timeouts) must surface EPIPE from write(2),
        // not kill the app with SIGPIPE. SO_NOSIGPIPE on accepted fds is
        // set in handleClient as well; ignore process-wide as the backstop.
        _ = Self.ignoreSigpipeOnce
    }

    private static let ignoreSigpipeOnce: Void = {
        signal(SIGPIPE, SIG_IGN)
        return ()
    }()

    deinit {
        stop()
    }

    /// Start, or heal a running listener whose socket file was unlinked or
    /// stolen underneath it (test/snapshot instances share this path): the
    /// fd keeps listening on an orphan inode while `isRunning` stays true,
    /// so an unconditional early return would never rebind the path.
    func start() {
        queue.sync {
            var reboundReason: String?
            if isRunning {
                guard !socketPathIsOurs() else { return }
                reboundReason = socketFileExists() ? "path stolen" : "file missing"
                stopLocked(logStop: false)
            }
            if startLocked(), let reboundReason {
                PersistentLogStore.shared.log("cli · control socket rebound (\(reboundReason))")
            }
        }
    }

    @discardableResult
    private func startLocked() -> Bool {
        let dirURL = ControlSocketConfig.directoryURL
        let sockURL = ControlSocketConfig.socketURL

        do {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            // createDirectory ignores attributes when the dir already
            // exists, so enforce 0700 unconditionally.
            if chmod(dirURL.path, 0o700) != 0 {
                PersistentLogStore.shared.log("cli · failed to chmod socket dir 0700 (errno \(errno))")
                return false
            }
        } catch {
            PersistentLogStore.shared.log("cli · failed to create socket dir: \(error.localizedDescription)")
            return false
        }

        // A live foreign listener owns the path (another instance): stand
        // down instead of unlinking its socket and stealing it back on
        // every wake/activation. A stale file from a dead instance refuses
        // the probe connect and falls through to the rebind below.
        if socketPathIsSocket(), foreignListenerAnswers(sockURL.path) {
            PersistentLogStore.shared.log("cli · control socket owned by another instance; standing down")
            return false
        }
        unlink(sockURL.path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            PersistentLogStore.shared.log("cli · socket() failed: \(errno)")
            return false
        }

        guard var addr = ControlSocket.makeAddress(path: sockURL.path) else {
            close(fd)
            PersistentLogStore.shared.log("cli · socket path too long")
            return false
        }

        // Bind under a restrictive umask so the socket is born 0600 — no
        // window where it exists at umask permissions before a chmod.
        let oldUmask = umask(0o077)
        let bindResult = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        _ = umask(oldUmask)
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            PersistentLogStore.shared.log("cli · bind() failed: \(err)")
            return false
        }

        // Belt and braces: verify 0600 stuck.
        if chmod(sockURL.path, 0o600) != 0 {
            let err = errno
            close(fd)
            unlink(sockURL.path)
            PersistentLogStore.shared.log("cli · failed to chmod socket 0600 (errno \(err))")
            return false
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            unlink(sockURL.path)
            PersistentLogStore.shared.log("cli · listen() failed: \(err)")
            return false
        }

        // Non-blocking accept loop via DispatchSource.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        // The cancel handler is the sole closer of its captured fd.
        // stopLocked never closes synchronously: a heal rebinds in the
        // same queue block, the old fd number would be reused for the
        // new listener, and a late handler reading `listenFD` would
        // close the new listener instead of the old one.
        let boundFD = fd
        source.setCancelHandler { close(boundFD) }
        boundIdentity = captureIdentity(of: sockURL.path)
        listenFD = fd
        readSource = source
        isRunning = true
        source.resume()
        PersistentLogStore.shared.log("cli · control socket ready (0600)")
        return true
    }

    func stop() {
        queue.sync { stopLocked() }
    }

    private func stopLocked(logStop: Bool = true) {
        guard isRunning || listenFD >= 0 else { return }
        // Only unlink our own inode: if another instance stole the path,
        // removing its socket file would break that listener instead.
        let unlinkOurs = socketPathIsOurs()
        isRunning = false
        // No synchronous close(listenFD) here: the source's cancel handler
        // closes its captured fd, and keeping the old fd open until then
        // stops a same-block heal rebind from reusing its number.
        readSource?.cancel()
        readSource = nil
        listenFD = -1
        boundIdentity = nil
        if unlinkOurs {
            unlink(ControlSocketConfig.socketURL.path)
        }
        if logStop {
            PersistentLogStore.shared.log("cli · control socket stopped")
        }
    }

    /// True when the path on disk is still the socket this instance bound.
    /// False after an external unlink, when another instance stole the
    /// path, or when the bind-time capture failed (next start rebinds and
    /// recaptures).
    private func socketPathIsOurs() -> Bool {
        guard let boundIdentity, let pathIdentity = captureIdentity(of: ControlSocketConfig.socketURL.path) else {
            return false
        }
        return pathIdentity == boundIdentity
    }

    private func socketFileExists() -> Bool {
        captureIdentity(of: ControlSocketConfig.socketURL.path) != nil
    }

    private func socketPathIsSocket() -> Bool {
        var st = stat()
        guard stat(ControlSocketConfig.socketURL.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFSOCK
    }

    /// Identity of the socket file at `path`, or nil when missing/not a socket.
    private func captureIdentity(of path: String) -> BoundIdentity? {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else { return nil }
        return BoundIdentity(ino: st.st_ino, dev: st.st_dev)
    }

    /// True when something accepts connections at `path` right now.
    private func foreignListenerAnswers(_ path: String) -> Bool {
        let fd = ControlSocket.connect(path: path)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    private func acceptPendingConnections() {
        while listenFD >= 0 {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EWOULDBLOCK || errno == EAGAIN { break }
                break
            }
            handleClient(clientFD)
        }
    }

    private func handleClient(_ clientFD: Int32) {
        // Enforce same-UID peer identity at the kernel boundary. Every
        // accepted connection is logged, verified or rejected.
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        let caller = resolveCallerName(clientFD)
        guard getpeereid(clientFD, &peerUID, &peerGID) == 0 else {
            PersistentLogStore.shared.log("cli · rejected connection from \(caller) · getpeereid failed (errno \(errno))")
            close(clientFD)
            return
        }
        guard peerUID == getuid() else {
            PersistentLogStore.shared.log("cli · rejected connection from \(caller) · uid \(peerUID) != \(getuid())")
            close(clientFD)
            return
        }
        PersistentLogStore.shared.log("cli · connection from \(caller)")
        let handler = self.handler

        DispatchQueue.global(qos: .userInitiated).async {
            // Ensure blocking reads with a bounded timeout on the accepted socket
            // (BSD/macOS may inherit O_NONBLOCK from listenFD) and ignore SIGPIPE.
            let clientFlags = fcntl(clientFD, F_GETFL, 0)
            if clientFlags >= 0 {
                _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
            }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            let lineData = ControlSocket.readLine(fd: clientFD, maxBytes: ControlSocketConfig.maxPayloadBytes, timeoutSeconds: 5)
            let request: ControlRequest
            do {
                request = try JSONDecoder().decode(ControlRequest.self, from: lineData)
            } catch {
                let errResp = ControlResponse.failure(
                    id: "invalid",
                    method: "unknown",
                    code: "invalid_request",
                    message: "Invalid JSON request: \(error.localizedDescription)",
                    exitCode: 1
                )
                Self.writeAndClose(errResp, fd: clientFD)
                return
            }

            Task {
                let response = await handler(request, caller)
                Self.writeAndClose(response, fd: clientFD)
            }
        }
    }

    private static func writeAndClose(_ response: ControlResponse, fd: Int32) {
        defer { close(fd) }
        guard var data = try? JSONEncoder().encode(response) else { return }
        data.append(0x0A)
        ControlSocket.writeAll(fd: fd, data: data)
    }

    private func resolveCallerName(_ clientFD: Int32) -> String {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(clientFD, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0, pid > 0 else {
            return "uid:\(getuid())"
        }
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let count = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        if count > 0 {
            let full = String(cString: pathBuf)
            return "\(URL(fileURLWithPath: full).lastPathComponent)(\(pid))"
        }
        return "pid:\(pid)"
    }
}
