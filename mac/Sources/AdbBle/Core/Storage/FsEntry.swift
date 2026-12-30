import Foundation

struct FsEntry: Sendable {
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date
}
