import Foundation
import Network
import UniformTypeIdentifiers

extension PhoneFs: WebDavBackend {
    // Witnesses pin the unlabeled/defaulted variants to protocol shape.
    // WebDavServer owns its own short listingCacheTTL, so bypass PhoneFs's 5 min cache.
    func list(_ path: String) async throws -> [FsEntry] {
        try await list(path, useCache: false)
    }

    func write(_ path: String, fromFile file: URL) async throws {
        try await write(path, fromFile: file, share: false, resumeFrom: 0, onProgress: nil)
    }
}
