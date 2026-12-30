import Foundation

extension PhoneFs {
    /// Exact-case path for `path`: each component resolved against its
    /// parent listing (exact match first, then case-insensitive — same rule
    /// as WebDAV). Stops canonicalizing at the first unlistable level.
    static func canonicalPhonePath(fs: PhoneFs, path: String) async -> (path: String, name: String) {
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty else { return ("/", "/") }
        var resolved: [String] = []
        var current = "/"
        for component in components {
            guard let entries = try? await fs.list(current),
                  let entry = WebDavServer.matchEntry(name: component, in: entries)
            else { break }
            resolved.append(entry.name)
            current = PhoneFs.childPath(current, entry.name)
        }
        if resolved.count == components.count {
            return (current, resolved.last ?? "/")
        }
        let remainder = components[resolved.count...]
        let prefix = resolved.isEmpty ? "" : "/" + resolved.joined(separator: "/")
        return (prefix + "/" + remainder.joined(separator: "/"), components.last ?? "/")
    }
}
