import CryptoKit
import Foundation

struct WhatsNewEntry: Identifiable, Hashable {
    let id: String
    let lead: String
    let detail: String
}

struct WhatsNewSection: Identifiable, Hashable {
    enum Kind: String {
        case breaking = "Breaking changes"
        case features = "Features"
        case fixes = "Fixes"
    }

    let kind: Kind
    let entries: [WhatsNewEntry]
    var id: String { kind.rawValue }
}

struct WhatsNewRelease: Hashable {
    let title: String
    let date: String?
    let sections: [WhatsNewSection]
    let raw: String

    var isUnreleased: Bool { title.caseInsensitiveCompare("Unreleased") == .orderedSame }
    var entryCount: Int { sections.reduce(0) { $0 + $1.entries.count } }
}

/// Reads the bundled CHANGELOG.md (Kami format) and decides when the What's New
/// window should appear. The window shows once per version, build and changelog
/// text, so every app update that changes the notes opens it one time.
enum WhatsNewStore {
    static let seenDefaultsKey = "whatsNewLastSeenFingerprint"

    static func currentRelease(version: String) -> WhatsNewRelease? {
        guard let url = Bundle.main.url(forResource: "CHANGELOG", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return parse(text, version: version)
    }

    static func parse(_ text: String, version: String) -> WhatsNewRelease? {
        let rawSections = split(text)
        guard !rawSections.isEmpty else { return nil }

        let unreleased = rawSections.first { $0.title.caseInsensitiveCompare("Unreleased") == .orderedSame }
        let versioned = rawSections.first { $0.title == version || $0.title.hasPrefix(version + " (") }

        if let unreleased {
            let release = release(from: unreleased)
            if release.entryCount > 0 { return release }
        }
        if let versioned {
            let release = release(from: versioned)
            if release.entryCount > 0 { return release }
        }
        return nil
    }

    static func fingerprint(for release: WhatsNewRelease, version: String) -> String {
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? ""
        let input = "\(version)|\(build)|\(release.raw)"
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func shouldShow(release: WhatsNewRelease, version: String) -> Bool {
        let defaults = UserDefaults.standard
        return defaults.string(forKey: seenDefaultsKey) != fingerprint(for: release, version: version)
    }

    static func markSeen(release: WhatsNewRelease, version: String) {
        UserDefaults.standard.set(fingerprint(for: release, version: version), forKey: seenDefaultsKey)
    }

    // MARK: - Markdown parsing

    private struct RawSection {
        let title: String
        let lines: [String]
    }

    private static func split(_ text: String) -> [RawSection] {
        var sections: [RawSection] = []
        var title: String?
        var lines: [String] = []

        func flush() {
            if let title {
                sections.append(RawSection(title: title, lines: lines))
            }
            title = nil
            lines = []
        }

        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("## ") {
                flush()
                title = line
                    .dropFirst(3)
                    .replacingOccurrences(of: "[", with: "")
                    .replacingOccurrences(of: "]", with: "")
                    .trimmingCharacters(in: .whitespaces)
            } else if title != nil {
                lines.append(line)
            }
        }
        flush()
        return sections
    }

    private static func release(from raw: RawSection) -> WhatsNewRelease {
        var sections: [WhatsNewSection] = []
        var kind: WhatsNewSection.Kind?
        var entries: [(lead: String, detail: [String])] = []
        var current: (lead: String, detail: [String])?

        func flushEntry() {
            guard let entry = current else { return }
            let detail = entry.detail.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            entries.append((entry.lead, detail.isEmpty ? [] : [detail]))
            current = nil
        }

        func flushSection() {
            flushEntry()
            guard let kind, !entries.isEmpty else {
                entries = []
                return
            }
            let parsed = entries.enumerated().map { index, entry in
                WhatsNewEntry(
                    id: "\(raw.title)-\(kind.rawValue)-\(index)",
                    lead: entry.lead,
                    detail: entry.detail.first ?? ""
                )
            }
            sections.append(WhatsNewSection(kind: kind, entries: parsed))
            entries = []
        }

        for line in raw.lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("### ") {
                flushSection()
                let heading = trimmed.dropFirst(4).lowercased()
                if heading.hasPrefix("breaking") {
                    kind = .breaking
                } else if heading.hasPrefix("feature") {
                    kind = .features
                } else if heading.hasPrefix("fix") {
                    kind = .fixes
                } else {
                    kind = nil
                }
                continue
            }
            guard kind != nil else { continue }
            if trimmed.isEmpty {
                flushEntry()
                continue
            }
            if let numbered = numberedBody(trimmed) {
                flushEntry()
                let parts = splitLead(numbered)
                current = (parts.lead, parts.detail.isEmpty ? [] : [parts.detail])
                continue
            }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushEntry()
                let body = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                let parts = splitLead(body)
                current = (parts.lead, parts.detail.isEmpty ? [] : [parts.detail])
                continue
            }
            if current != nil {
                current?.detail.append(trimmed)
            }
        }
        flushSection()

        let date = raw.title.firstIndex(of: "(").flatMap { start -> String? in
            guard let end = raw.title.firstIndex(of: ")"), start < end else { return nil }
            return String(raw.title[raw.title.index(after: start)..<end])
        }
        let title = raw.title.components(separatedBy: " (").first?.trimmingCharacters(in: .whitespaces) ?? raw.title
        let rawBlock = ([raw.title] + raw.lines).joined(separator: "\n")
        return WhatsNewRelease(title: title, date: date, sections: sections, raw: rawBlock)
    }

    private static func numberedBody(_ line: String) -> String? {
        guard let dot = line.firstIndex(of: "."), dot != line.startIndex else { return nil }
        let prefix = line[line.startIndex..<dot]
        guard prefix.allSatisfy(\.isNumber) else { return nil }
        let rest = line[line.index(after: dot)...]
        guard rest.first?.isWhitespace == true else { return nil }
        return rest.trimmingCharacters(in: .whitespaces)
    }

    private static func splitLead(_ text: String) -> (lead: String, detail: String) {
        guard text.hasPrefix("**") else { return ("", text) }
        let searchStart = text.index(text.startIndex, offsetBy: 2)
        guard let close = text.range(of: "**", range: searchStart..<text.endIndex) else {
            return ("", text)
        }
        let lead = String(text[searchStart..<close.lowerBound]).trimmingCharacters(in: .whitespaces)
        var rest = String(text[close.upperBound...]).trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix(":") {
            rest.removeFirst()
            rest = rest.trimmingCharacters(in: .whitespaces)
        }
        return (lead, rest)
    }
}
