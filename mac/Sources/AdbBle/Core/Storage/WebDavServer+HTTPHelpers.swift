import Foundation
import Network
import UniformTypeIdentifiers

extension WebDavServer {
    static func href(prefix: String, path: String, name: String?, isDirectory: Bool) -> String {
        let base = path == "/" ? "" : path
        let raw = name.map { "\(base)/\($0)" } ?? base
        let full = prefix.isEmpty ? raw : (raw.isEmpty ? prefix : prefix + raw)
        let encoded = full.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        return isDirectory ? encoded + "/" : (encoded.isEmpty ? "/" : encoded)
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    static func decodePath(_ target: String) -> String {
        let raw = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        let decoded = raw.removingPercentEncoding ?? raw
        let trimmed = decoded.hasSuffix("/") && decoded.count > 1 ? String(decoded.dropLast()) : decoded
        return trimmed.isEmpty ? "/" : trimmed
    }

    /// `bytes=0-99` / `bytes=100-` / `bytes=-500`.
    static func parseRange(_ header: String, size: Int64) -> ClosedRange<Int64>? {
        guard header.hasPrefix("bytes="), size > 0 else { return nil }
        let spec = header.dropFirst("bytes=".count).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]), suffix > 0 else { return nil }
            return max(0, size - suffix)...(size - 1)
        }
        guard let start = Int64(parts[0]), start < size else { return nil }
        let end = parts[1].isEmpty ? size - 1 : min(Int64(parts[1]) ?? size - 1, size - 1)
        guard end >= start else { return nil }
        return start...end
    }

    static func isEphemeralMeta(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name == ".DS_Store" || name == ".VolumeIcon.icns" || name.hasPrefix("._")
    }

    /// macOS indexer/trash trees that must never reach `/sdcard`; `.metadata_*`
    /// answers 200 to silence Spotlight.
    static func blockedSystemPath(_ path: String) -> Int? {
        let name = (path as NSString).lastPathComponent
        if name.hasPrefix(".metadata_") { return 200 }
        let blocked: Set<String> = [
            ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100",
        ]
        if path.split(separator: "/").contains(where: { blocked.contains(String($0)) }) { return 404 }
        return nil
    }

    static func mime(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? "application/octet-stream" : (UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream")
    }

    /// One formatter: a response head carries a Date and Finder sends many.
    static func httpDate(_ date: Date) -> String {
        httpDateFormat.string(from: date)
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 207: return "Multi-Status"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        default: return "Status"
        }
    }
}
