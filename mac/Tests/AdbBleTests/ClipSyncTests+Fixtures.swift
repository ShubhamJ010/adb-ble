import Foundation
import XCTest
@testable import AdbBle

extension ClipSyncTests {
    func makeStore(
        inMemory: Bool = true,
        retentionHours: Int = ClipConstants.defaultRetentionHours
    ) -> (MacClipStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adble-clip-tests-\(UUID().uuidString)", isDirectory: true)
        let store = MacClipStore(directory: dir, inMemory: inMemory, retentionHours: retentionHours)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return (store, dir)
    }
    func wireItem(
        seq: Int64,
        key: String,
        kind: Int = ClipKind.text,
        text: String? = nil,
        origin: Int = ClipOrigin.phoneCopy,
        lastCopied: Int64 = 1_000,
        firstCopied: Int64? = nil,
        copyCount: Int = 1,
        pinned: Bool = false,
        sensitive: Bool = false,
        byteSize: Int64 = 0
    ) -> ClipWireItem {
        var dict: [String: Any] = [
            "s": seq,
            "dk": key,
            "k": kind,
            "ct": ClipSubtype.plain,
            "o": origin,
            "f": firstCopied ?? lastCopied,
            "l": lastCopied,
            "c": copyCount,
            "b": byteSize,
            "w": 0,
            "h": 0,
            "se": sensitive,
            "pi": pinned,
        ]
        if let text { dict["tx"] = text }
        return ClipWireItem(dict: dict)
    }

}
