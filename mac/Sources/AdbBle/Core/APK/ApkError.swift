import Compression
import Foundation

enum ApkError: LocalizedError {
    case notAZip
    case manifestMissing
    case unreadableEntry(String)

    var errorDescription: String? {
        switch self {
        case .notAZip:
            return "This file is not a readable APK archive."
        case .manifestMissing:
            return "This APK has no AndroidManifest.xml."
        case .unreadableEntry(let name):
            return "This APK's \(name) is not readable."
        }
    }
}
