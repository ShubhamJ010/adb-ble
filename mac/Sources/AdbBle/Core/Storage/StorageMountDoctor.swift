import Darwin
import Foundation

/// One-shot launch sweep for WebDAV mounts whose server died with a hard kill.
///
/// `kill -9` or a crash skips `willTerminate`, so the NetFS mount outlives the
/// loopback `WebDavServer` that answered it. Every `getattrlist(2)` on that path
/// then blocks in the kernel: Finder, file pickers and anything that enumerates
/// `/Volumes` freeze until the mount goes away, and `umount -f` blocks too. The
/// way out is killing the `webdavfs_agent` that owns the dead origin — the
/// kernel detaches the mount with it.
///
/// Runs once at launch, off the main thread, and only touches loopback / `.local`
/// WebDAV mounts that have no listener. A live mount is never touched: the port
/// is probed before anything is killed.
enum StorageMountDoctor {
    struct Outcome {
        var cleared: [String] = []
        var stuck: [String] = []
    }

    @discardableResult
    static func sweepStaleLoopbackMounts() -> Outcome {
        var outcome = Outcome()

        for mount in mountTable() where mount.fileSystem == "webdav" {
            guard let origin = loopbackOrigin(mount.source) else { continue }
            guard !isListening(host: origin.host, port: origin.port) else { continue }

            // Match on `host:port/` rather than the whole URL: the trailing
            // slash keeps 5522 from matching 55223.
            let token = "\(origin.host):\(origin.port)/"
            for pid in helperPIDs(matching: token) {
                kill(pid, SIGKILL)
            }

            // Killing the helper stops the blocking `getattrlist` immediately,
            // but the kernel can keep the entry in the cached mount table for a
            // while. A force unmount removes it, and is only safe now that the
            // helper is gone — on a live helper it is the call that hangs.
            var detached = waitForDetach(path: mount.path, attempts: 10)
            if !detached {
                _ = StorageMount.runTool("/sbin/umount", ["-f", mount.path], timeout: 5)
                detached = waitForDetach(path: mount.path, attempts: 50)
            }

            if detached {
                outcome.cleared.append(mount.path)
            } else {
                outcome.stuck.append(mount.path)
            }
        }
        return outcome
    }

    // MARK: - Pure helpers

    /// The origin of a loopback or Bonjour-hosted share, or `nil` for anything
    /// this app could not have mounted.
    static func loopbackOrigin(_ source: String) -> (host: String, port: Int)? {
        guard let url = URL(string: source), let host = url.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        let isOwnFamily = host == "127.0.0.1" || host == "::1" || host == "localhost"
            || host.hasSuffix(".local")
        guard isOwnFamily else { return nil }
        return (host, url.port ?? 80)
    }

    /// True when something accepts a TCP connection on `host:port`. `.local`
    /// names resolve through mDNS, so a phone that is off answers `false`.
    static func isListening(host: String, port: Int) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM

        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list else {
            return false
        }
        defer { freeaddrinfo(first) }

        var node: UnsafeMutablePointer<addrinfo>? = first
        while let address = node {
            let fd = socket(address.pointee.ai_family, address.pointee.ai_socktype, address.pointee.ai_protocol)
            if fd >= 0 {
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
                if connect(fd, address.pointee.ai_addr, address.pointee.ai_addrlen) == 0 {
                    close(fd)
                    return true
                }
                if errno == EINPROGRESS {
                    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&descriptor, 1, 400) == 1 {
                        var error: Int32 = 0
                        var length = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
                        close(fd)
                        if error == 0 { return true }
                    } else {
                        close(fd)
                    }
                } else {
                    close(fd)
                }
            }
            node = address.pointee.ai_next
        }
        return false
    }

    // MARK: - System calls

    private static func mountTable() -> [(source: String, path: String, fileSystem: String)] {
        // `MNT_NOWAIT` reads the cached table: this must never touch a mount.
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }

        let entries = UnsafeMutablePointer<statfs>.allocate(capacity: Int(count))
        defer { entries.deallocate() }

        let size = Int32(Int(count) * MemoryLayout<statfs>.stride)
        let actual = getfsstat(entries, size, MNT_NOWAIT)
        guard actual > 0 else { return [] }

        return (0..<min(Int(actual), Int(count))).map { index in
            let entry = entries[index]
            return (
                source: cString(entry.f_mntfromname),
                path: cString(entry.f_mntonname),
                fileSystem: cString(entry.f_fstypename)
            )
        }
    }

    /// PIDs of the `webdavfs_agent` processes serving `token` (`host:port/`).
    private static func helperPIDs(matching token: String) -> [Int32] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,command="]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }

        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return data.split(separator: 0x0A).compactMap { line in
            let text = String(decoding: line, as: UTF8.self)
            guard text.contains("webdavfs_agent"), text.contains(token) else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            return Int32(trimmed.prefix { $0.isNumber })
        }
    }

    /// The kernel drops the mount after its helper dies, but the cached mount
    /// table can list it for a while; the path already answers `EIO` instead of
    /// blocking in that window. This runs off the main thread at launch only.
    private static func waitForDetach(path: String, attempts: Int) -> Bool {
        for _ in 0..<attempts {
            if !mountTable().contains(where: { $0.path == path }) { return true }
            usleep(100_000)
        }
        return false
    }

    private static func cString<T>(_ tuple: T) -> String {
        var value = tuple
        return withUnsafePointer(to: &value) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { chars in
                String(cString: chars)
            }
        }
    }
}
