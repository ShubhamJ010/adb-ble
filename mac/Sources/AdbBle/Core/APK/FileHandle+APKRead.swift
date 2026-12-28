import Compression
import Foundation

extension FileHandle {
    /// Positioned read: Quick Look extensions have no file mapping helpers, and
    /// the zip reader wants small random reads only.
    func read(from offset: Int, count: Int) throws -> Data? {
        guard offset >= 0, count > 0 else { return Data() }
        try seek(toOffset: UInt64(offset))
        return try read(upToCount: count)
    }
}
