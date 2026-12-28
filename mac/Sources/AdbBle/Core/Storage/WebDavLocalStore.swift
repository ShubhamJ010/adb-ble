import Foundation
import Network
import UniformTypeIdentifiers

protocol WebDavBackend: AnyObject {
    func list(_ path: String) async throws -> [FsEntry]
    func stream(_ path: String, offset: Int64, length: Int64) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse)
    func write(_ path: String, fromFile file: URL) async throws
    func delete(_ path: String) async throws
    func makeCollection(_ path: String) async throws
    func move(_ from: String, to: String) async throws
}
