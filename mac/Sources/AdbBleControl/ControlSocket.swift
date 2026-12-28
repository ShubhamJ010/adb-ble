import Darwin
import Foundation

public enum ControlSocket {
    public static func makeAddress(path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = path.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                pathBytes.withUnsafeBufferPointer { src in
                    _ = strncpy(dst, src.baseAddress, maxLen - 1)
                }
            }
        }
        return addr
    }

    /// Connects to the Unix socket at `path`; returns -1 and sets `errno` on failure.
    public static func connect(path: String) -> Int32 {
        guard var addr = makeAddress(path: path) else { return -1 }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        let result = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            let err = errno
            close(fd)
            errno = err
            return -1
        }
        return fd
    }

    @discardableResult
    public static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }

    /// Reads until newline (not included), EOF, `maxBytes`, or the deadline
    /// passes. The deadline keeps a wedged peer from hanging the caller
    /// forever (CLI default 600s covers the longest server op; the server
    /// passes its 5s request-read budget; doctor passes 5s).
    public static func readLine(fd: Int32, maxBytes: Int, timeoutSeconds: Int = 600) -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = ProcessInfo.processInfo.systemUptime + Double(max(0, timeoutSeconds))
        while buffer.count < maxBytes {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(min(remaining * 1000, Double(Int32.max)))
            if poll(&pfd, 1, waitMs) <= 0 { break }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            if chunk[0..<n].contains(0x0A) { break }
        }
        return buffer.split(separator: 0x0A, maxSplits: 1).first.map { Data($0) } ?? buffer
    }
}
