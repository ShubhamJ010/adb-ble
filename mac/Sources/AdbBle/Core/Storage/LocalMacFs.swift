import Foundation

/// Mac-side backend for the phone→Mac WebDAV share. Phone file managers
/// (Solid Explorer, MiXplorer, Cx) browse Mac folders through the same
/// `WebDavServer` engine the Finder mount uses. Jail is absolute: every
/// path resolves under a chosen root, dotfiles never list.
final class LocalMacFs: WebDavBackend {

    enum Scope: String, CaseIterable {
        case curated
        case home
        case custom
    }

    private let scope: Scope
    private let customRoot: URL?

    /// Curated virtual root: these names map to real home folders.
    static let curatedNames = ["Downloads", "Desktop", "Documents", "Pictures"]

    init(scope: Scope, customRoot: URL? = nil) {
        self.scope = scope
        self.customRoot = customRoot?.standardizedFileURL
    }

    /// Real directory behind a virtual component list (`[]` = share root).
    /// Throws 404 for anything outside the jail or unknown curated name.
    private func resolve(_ components: [String]) throws -> URL {
        var base: URL
        var rest: [String]
        switch scope {
        case .curated:
            // Empty path (virtual root) never resolves to a real folder:
            // mutations on "/" must 404, not touch $HOME. Listing "/" is
            // answered from curatedNames in list() without resolve().
            guard let first = components.first else { throw FsError.failed(404) }
            guard Self.curatedNames.contains(first) else { throw FsError.failed(404) }
            base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(first)
            rest = Array(components.dropFirst())
        case .home:
            base = FileManager.default.homeDirectoryForCurrentUser
            rest = components
        case .custom:
            guard let customRoot else { throw FsError.failed(404) }
            base = customRoot
            rest = components
        }
        var url = base
        for component in rest {
            // Dot-prefixed components never resolve: list() hides dotfiles,
            // so reads/writes must not reach them by guessed path either.
            if component.isEmpty || component.hasPrefix(".") {
                throw FsError.failed(404)
            }
            url.appendPathComponent(component)
        }
        let resolved = url.standardizedFileURL
        let root = base.standardizedFileURL
        guard resolved == root || resolved.path.hasPrefix(root.path + "/") else {
            throw FsError.failed(404)
        }
        // Symlink escape: a linked folder inside the root must not reach
        // outside it (e.g. Downloads/link -> ~/.ssh).
        let real = resolved.resolvingSymlinksInPath()
        let realRoot = root.resolvingSymlinksInPath()
        guard real == realRoot || real.path.hasPrefix(realRoot.path + "/") else {
            throw FsError.failed(404)
        }
        return resolved
    }

    private func components(_ path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    func list(_ path: String) async throws -> [FsEntry] {
        let comps = components(path)
        if scope == .curated, comps.isEmpty {
            let home = FileManager.default.homeDirectoryForCurrentUser
            return Self.curatedNames.compactMap { name -> FsEntry? in
                let url = home.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
                // Real folder mtime. Date() here changed every PROPFIND and
                // sent polling clients into a reload loop.
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))
                    .flatMap { $0.contentModificationDate } ?? Date.distantPast
                return FsEntry(name: name, isDirectory: isDir.boolValue, size: 0, modified: modified)
            }
        }
        let url = try resolve(comps)
        let contents = try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: [])
        let realRoot = url.resolvingSymlinksInPath()
        return contents
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            // Symlinks escaping the root stay invisible: stat() resolves via
            // this listing, so an unfiltered escape would answer PROPFIND 207.
            .filter {
                let real = $0.resolvingSymlinksInPath()
                return real == realRoot || real.path.hasPrefix(realRoot.path + "/")
            }
            .map { entry in
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                return FsEntry(
                    name: entry.lastPathComponent,
                    isDirectory: values?.isDirectory ?? false,
                    size: Int64(values?.fileSize ?? 0),
                    modified: values?.contentModificationDate ?? Date.distantPast)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func stream(_ path: String, offset: Int64, length: Int64) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        let url = try resolve(components(path))
        let responseURL = URL(string: "http://127.0.0.1/local")!
        let response = HTTPURLResponse(url: responseURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let handle = try FileHandle(forReadingFrom: url)
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task.detached(priority: .userInitiated) {
                defer { try? handle.close() }
                do {
                    try handle.seek(toOffset: UInt64(max(0, offset)))
                    var remaining = length
                    while remaining > 0 {
                        let want = Int(min(remaining, 512 * 1024))
                        let chunk = try handle.read(upToCount: want) ?? Data()
                        if chunk.isEmpty { break }
                        continuation.yield(chunk)
                        remaining -= Int64(chunk.count)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (stream, response)
    }

    /// Mutation target: share root itself is never writable/deletable.
    /// Curated roots ("/Downloads" etc.) count as roots: only MKCOL may
    /// name them (no-op when present), never DELETE/PUT/MOVE onto them.
    private func mutationTarget(_ path: String, allowCuratedRoot: Bool = false) throws -> URL {
        let comps = components(path)
        guard !comps.isEmpty else { throw FsError.failed(405) }
        if scope == .curated, comps.count == 1, !allowCuratedRoot {
            throw FsError.failed(405)
        }
        return try resolve(comps)
    }

    /// Parent dirs created, existing dest replaced, item moved into place.
    private func place(_ src: URL, at dest: URL) throws {
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        do {
            try FileManager.default.moveItem(at: src, to: dest)
        } catch {
            try FileManager.default.copyItem(at: src, to: dest)
        }
    }

    func write(_ path: String, fromFile file: URL) async throws {
        try place(file, at: mutationTarget(path))
    }

    func delete(_ path: String) async throws {
        let url = try mutationTarget(path)
        guard FileManager.default.fileExists(atPath: url.path) else { throw FsError.failed(404) }
        try FileManager.default.removeItem(at: url)
    }

    func makeCollection(_ path: String) async throws {
        let url = try mutationTarget(path, allowCuratedRoot: true)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
            if isDir.boolValue { return }
            throw FsError.failed(405)
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func move(_ from: String, to: String) async throws {
        let src = try mutationTarget(from)
        let dest = try mutationTarget(to)
        guard FileManager.default.fileExists(atPath: src.path) else { throw FsError.failed(404) }
        try place(src, at: dest)
    }
}
