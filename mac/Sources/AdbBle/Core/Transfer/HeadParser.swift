import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fetched Open Graph / HTML metadata and pre-sized preview images for a URL.
enum HeadParser {
    struct Result {
        var title: String?
        var description: String?
        var siteName: String?
        var imageURL: URL?
        var iconURL: URL?
    }

    static let metaRegex = try! NSRegularExpression(
        pattern: #"<meta\b([^>]*?)>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    static let linkRegex = try! NSRegularExpression(
        pattern: #"<link\b([^>]*?)>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    static let titleRegex = try! NSRegularExpression(
        pattern: #"<title\b[^>]*>(.*?)</title>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    static let attrRegex = try! NSRegularExpression(
        pattern: #"([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#,
        options: []
    )

    static func parse(html: String, baseURL: URL) -> Result {
        let headSlice: String
        if let endRange = html.range(of: "</head>", options: .caseInsensitive) {
            headSlice = String(html[..<endRange.upperBound])
        } else {
            headSlice = html
        }

        var metaByKey: [String: String] = [:]
        let nsHead = headSlice as NSString
        let fullRange = NSRange(location: 0, length: nsHead.length)

        for match in metaRegex.matches(in: headSlice, range: fullRange) {
            let attrs = parseAttributes(nsHead.substring(with: match.range(at: 1)))
            guard let content = attrs["content"].map(cleanText), !content.isEmpty else { continue }
            if let prop = attrs["property"]?.lowercased(), !prop.isEmpty, metaByKey[prop] == nil {
                metaByKey[prop] = content
            }
            if let name = attrs["name"]?.lowercased(), !name.isEmpty, metaByKey[name] == nil {
                metaByKey[name] = content
            }
            if let itemprop = attrs["itemprop"]?.lowercased(), !itemprop.isEmpty, metaByKey["itemprop:\(itemprop)"] == nil {
                metaByKey["itemprop:\(itemprop)"] = content
            }
        }

        var titleTag: String?
        if let titleMatch = titleRegex.firstMatch(in: headSlice, range: fullRange) {
            let candidate = cleanText(nsHead.substring(with: titleMatch.range(at: 1)))
            if !candidate.isEmpty { titleTag = candidate }
        }

        var bestIconURL: URL?
        var bestIconScore = -1
        for match in linkRegex.matches(in: headSlice, range: fullRange) {
            let attrs = parseAttributes(nsHead.substring(with: match.range(at: 1)))
            guard let relRaw = attrs["rel"]?.lowercased(),
                  let hrefRaw = attrs["href"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !hrefRaw.isEmpty
            else { continue }

            let relTokens = Set(relRaw.split(whereSeparator: \.isWhitespace).map(String.init))
            let score: Int
            if relTokens.contains("apple-touch-icon") || relTokens.contains("apple-touch-icon-precomposed") {
                score = 3
            } else if relTokens.contains("icon") {
                score = hrefRaw.lowercased().hasSuffix(".svg") ? 1 : 2
            } else {
                continue
            }

            if score > bestIconScore, let resolved = resolveURL(hrefRaw, baseURL: baseURL) {
                bestIconScore = score
                bestIconURL = resolved
            }
        }

        let title = metaByKey["og:title"]
            ?? metaByKey["twitter:title"]
            ?? metaByKey["itemprop:name"]
            ?? titleTag

        let description = metaByKey["og:description"]
            ?? metaByKey["twitter:description"]
            ?? metaByKey["description"]
            ?? metaByKey["itemprop:description"]

        let siteName = metaByKey["og:site_name"] ?? metaByKey["application-name"]

        let rawImage = metaByKey["og:image:secure_url"]
            ?? metaByKey["og:image"]
            ?? metaByKey["og:image:url"]
            ?? metaByKey["twitter:image"]
            ?? metaByKey["twitter:image:src"]
            ?? metaByKey["itemprop:image"]
        let imageURL = rawImage.flatMap { resolveURL($0, baseURL: baseURL) }

        return Result(
            title: title,
            description: description,
            siteName: siteName,
            imageURL: imageURL,
            iconURL: bestIconURL
        )
    }

    static func parseAttributes(_ raw: String) -> [String: String] {
        let ns = raw as NSString
        var out: [String: String] = [:]
        for match in attrRegex.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: match.range(at: 1)).lowercased()
            let valRange = [2, 3, 4]
                .map { match.range(at: $0) }
                .first { $0.location != NSNotFound }
            if let valRange {
                out[name] = ns.substring(with: valRange)
            }
        }
        return out
    }

    static func resolveURL(_ raw: String, baseURL: URL) -> URL? {
        let unescaped = decodeEntities(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !unescaped.isEmpty, !unescaped.hasPrefix("data:") else { return nil }
        return URL(string: unescaped, relativeTo: baseURL)?.absoluteURL
    }

    static func cleanText(_ raw: String) -> String {
        let unescaped = decodeEntities(raw)
        let collapsed = unescaped.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")

        let pattern = #"&#(x[0-9a-fA-F]+|[0-9]+);"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return out }
        let matches = regex.matches(in: out, range: NSRange(location: 0, length: (out as NSString).length))
        for match in matches.reversed() {
            let fullRange = match.range(at: 0)
            let code = (out as NSString).substring(with: match.range(at: 1))
            let scalarVal: UInt32? = code.hasPrefix("x") || code.hasPrefix("X")
                ? UInt32(code.dropFirst(), radix: 16)
                : UInt32(code, radix: 10)
            if let scalarVal, let scalar = UnicodeScalar(scalarVal),
               let swiftRange = Range(fullRange, in: out) {
                out.replaceSubrange(swiftRange, with: String(scalar))
            }
        }
        return out
    }
}
