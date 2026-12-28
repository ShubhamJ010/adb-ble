import CryptoKit
import Foundation
import SQLite3

enum ClipCursorApplyResult: Equatable {
    case applied(ClipSyncCursor)
    case reset
}
