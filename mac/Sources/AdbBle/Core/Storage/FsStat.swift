import Foundation

struct FsStat {
    let isDirectory: Bool
    let size: Int64
    let modified: Date
    let partSize: Int64
}
