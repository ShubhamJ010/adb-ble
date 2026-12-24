import CryptoKit
import Foundation

/// Clipboard constants shared with Android's `ClipItem`.
enum ClipKind {
    static let text = 0
    static let link = 1
    static let image = 2
}

enum ClipSubtype {
    static let plain = 0
    static let url = 1
    static let email = 2
    static let phone = 3
    static let otp = 4
    static let code = 5
}

enum ClipOrigin {
    static let phoneCopy = 0
    static let screenshot = 1
    static let tile = 2
    static let share = 3
    static let macPush = 4
}

enum ClipConstants {
    static let localDeviceID = "mac"
    static let defaultRetentionHours = 72
    static let minRetentionHours = 24
    static let maxRetentionHours = 168
    static let maxRows = 200
    static let maxItemBytes = 16384
    static let maxImageCacheBytes = 150 * 1024 * 1024
    static let duplicateDebounceMs: Int64 = 1200
    static let defaultPageLimit = 100
    static let maxPageLimit = 200
}

/// One row in the Mac clipboard store; mirrors Android's `ClipItem` plus the
/// device origin and cached local image path.
struct MacClipRecord: Identifiable, Equatable {
    let id: Int64
    var seq: Int64
    var sourceDeviceID: String
    var remoteSeq: Int64?
    var dedupeKey: String
    var kind: Int
    var contentSubtype: Int
    var origin: Int
    var firstCopiedAtMs: Int64
    var lastCopiedAtMs: Int64
    var copyCount: Int
    var textBody: String?
    var previewText: String?
    var mimeType: String?
    var byteSize: Int64
    var fileName: String?
    var displayName: String?
    var width: Int
    var height: Int
    var sourceApp: String?
    var isSensitive: Bool
    var isPinned: Bool
    var linkTitle: String?
    var localImagePath: String?

    var date: Date {
        Date(timeIntervalSince1970: Double(lastCopiedAtMs) / 1000)
    }

    var isImage: Bool { kind == ClipKind.image }

    var sha256: String? {
        if dedupeKey.hasPrefix("i:") {
            let value = String(dedupeKey.dropFirst(2))
            return value.count == 64 ? value : nil
        }
        return nil
    }

    var trimmedText: String {
        (textBody ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Unique masked label for sensitive rows in the feed.
    var maskedText: String {
        "•••••••• #\(id)"
    }
}

/// 16-byte CB01/L2CAP envelope: `seq` + `last_copied_at_ms` big-endian + UTF-8.
struct ClipTextEnvelope: Equatable {
    let seq: Int64
    let lastCopiedAtMs: Int64
    let text: String

    static func parse(_ data: Data) -> ClipTextEnvelope? {
        guard data.count >= 16 else { return nil }
        let bytes = [UInt8](data.prefix(16))
        let seq = bytes[0..<8].reduce(Int64(0)) { ($0 << 8) | Int64($1) }
        let ts = bytes[8..<16].reduce(Int64(0)) { ($0 << 8) | Int64($1) }
        let maxReasonableTs = Int64(Date().timeIntervalSince1970 * 1000) + 86_400_000
        guard seq >= 0, ts >= 0, ts <= maxReasonableTs else { return nil }
        let body = Data(data.dropFirst(16))
        return ClipTextEnvelope(
            seq: seq,
            lastCopiedAtMs: ts,
            text: String(decoding: body, as: UTF8.self)
        )
    }

    static func encode(seq: Int64, lastCopiedAtMs: Int64, text: String) -> Data {
        var data = Data()
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((seq >> shift) & 0xFF))
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((lastCopiedAtMs >> shift) & 0xFF))
        }
        data.append(Data(text.utf8))
        return data
    }
}

/// One phone history row decoded from the delta CBOR page.
struct ClipWireItem: Equatable {
    let seq: Int64
    let dedupeKey: String
    let kind: Int
    let contentSubtype: Int
    let origin: Int
    let firstCopiedAtMs: Int64
    let lastCopiedAtMs: Int64
    let copyCount: Int
    let textBody: String?
    let previewText: String?
    let mimeType: String?
    let byteSize: Int64
    let fileName: String?
    let displayName: String?
    let width: Int
    let height: Int
    let sourceApp: String?
    let isSensitive: Bool
    let isPinned: Bool

    init(dict: [String: Any]) {
        seq = Self.int(dict, "s")
        dedupeKey = dict["dk"] as? String ?? ""
        kind = Int(Self.int(dict, "k"))
        contentSubtype = Int(Self.int(dict, "ct"))
        origin = Int(Self.int(dict, "o"))
        firstCopiedAtMs = Self.int(dict, "f")
        lastCopiedAtMs = Self.int(dict, "l")
        copyCount = Int(Self.int(dict, "c", fallback: 1))
        textBody = dict["tx"] as? String
        previewText = dict["p"] as? String
        mimeType = dict["m"] as? String
        byteSize = Self.int(dict, "b")
        fileName = dict["fn"] as? String
        displayName = dict["dn"] as? String
        width = Int(Self.int(dict, "w"))
        height = Int(Self.int(dict, "h"))
        sourceApp = dict["sa"] as? String
        isSensitive = dict["se"] as? Bool ?? false
        isPinned = dict["pi"] as? Bool ?? false
    }

    private static func int(_ dict: [String: Any], _ key: String, fallback: Int64 = 0) -> Int64 {
        if let n = dict[key] as? Int64 { return n }
        if let n = dict[key] as? Int { return Int64(n) }
        if let n = dict[key] as? NSNumber { return n.int64Value }
        return fallback
    }
}

struct ClipHistoryPage: Equatable {
    let items: [ClipWireItem]
    let latestSeq: Int64
    let retentionHours: Int

    static func parse(_ data: Data) -> ClipHistoryPage? {
        guard let decoded = try? CborCodec.decode(data) as? [String: Any] else { return nil }
        let rawItems = decoded["items"] as? [Any] ?? []
        let items: [ClipWireItem] = rawItems.compactMap { raw in
            guard let dict = raw as? [String: Any] else { return nil }
            return ClipWireItem(dict: dict)
        }
        let latestSeq: Int64
        if let n = decoded["latestSeq"] as? Int64 {
            latestSeq = n
        } else if let n = decoded["latestSeq"] as? Int {
            latestSeq = Int64(n)
        } else {
            latestSeq = 0
        }
        let retention: Int
        if let n = decoded["retentionHours"] as? Int64 {
            retention = Int(n)
        } else if let n = decoded["retentionHours"] as? Int {
            retention = n
        } else {
            retention = ClipConstants.defaultRetentionHours
        }
        return ClipHistoryPage(items: items, latestSeq: latestSeq, retentionHours: retention)
    }
}

/// Persistent per-device sync cursor.
struct ClipSyncCursor: Equatable {
    var deviceID: String
    var contiguousSeq: Int64 = 0
    var seenSeqs: Set<Int64> = []
    var lastSyncAtMs: Int64 = 0
}

enum ClipTextClassifier {
    private static let urlToken = try? NSRegularExpression(pattern: "^https?://\\S+$", options: [.caseInsensitive])
    private static let emailToken = try? NSRegularExpression(pattern: "^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$")
    private static let phoneToken = try? NSRegularExpression(pattern: "^\\+?[0-9][0-9 ()\\-]{5,19}$")
    private static let otpToken = try? NSRegularExpression(pattern: "^\\d{4,8}$")
    private static let codeToken = try? NSRegularExpression(pattern: "^[A-Za-z0-9][A-Za-z0-9_\\-]{4,31}$")

    static func subtype(_ text: String) -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ClipSubtype.plain }
        if matches(urlToken, trimmed) { return ClipSubtype.url }
        if matches(emailToken, trimmed) { return ClipSubtype.email }
        if matches(otpToken, trimmed) { return ClipSubtype.otp }
        if matches(phoneToken, trimmed), trimmed.filter(\.isNumber).count >= 7 {
            return ClipSubtype.phone
        }
        if matches(codeToken, trimmed),
           trimmed.contains(where: \.isLetter),
           trimmed.contains(where: \.isNumber) {
            return ClipSubtype.code
        }
        return ClipSubtype.plain
    }

    static func kind(_ text: String) -> Int {
        subtype(text) == ClipSubtype.url ? ClipKind.link : ClipKind.text
    }

    static func isSensitive(_ text: String, subtype: Int) -> Bool {
        if subtype == ClipSubtype.otp { return true }
        let lower = text.lowercased()
        let needles = [
            "password", "passwd", "passcode", "secret", "api key", "api_key",
            "private key", "verification code", "one-time code", "2fa", "otp:",
        ]
        return needles.contains { lower.contains($0) }
    }

    static func preview(_ text: String) -> String {
        let single = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard single.count > 120 else { return single }
        return String(single.prefix(119)) + "…"
    }

    static func clampUTF8(_ text: String, maxBytes: Int) -> String {
        let bytes = text.utf8.count
        guard bytes > maxBytes else { return text }
        let target = maxBytes - 3
        guard target > 0 else { return "…" }
        var out = ""
        var used = 0
        for scalar in text.unicodeScalars {
            let size = scalar.utf8.count
            if used + size > target { break }
            out.unicodeScalars.append(scalar)
            used += size
        }
        return out + "…"
    }

    static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func matches(_ regex: NSRegularExpression?, _ text: String) -> Bool {
        guard let regex else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }
}

/// Phone HTTP/L2CAP path helpers.
enum ClipImagePath {
    static func path(sha: String) -> String {
        "/clip/image?sha=\(sha)"
    }

    static func thumbPath(sha: String) -> String {
        "/clip/image?sha=\(sha)&thumb=1"
    }

    static func isValidSHA(_ sha: String) -> Bool {
        guard sha.count == 64 else { return false }
        return sha.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 97 && scalar.value <= 102)
        }
    }

    static func path(
        sinceSeq: Int64,
        sinceTs: Int64,
        limit: Int,
        beforeTs: Int64? = nil,
        beforeSeq: Int64? = nil
    ) -> String {
        var path = "/clip/history?sinceSeq=\(sinceSeq)&sinceTs=\(sinceTs)&limit=\(limit)"
        if let beforeTs, let beforeSeq {
            path += "&beforeTs=\(beforeTs)&beforeSeq=\(beforeSeq)"
        }
        return path
    }
}
