import Foundation

final class FsListingCache {
    var store: [String: (expiry: Date, entries: [FsEntry])] = [:]
    let lock = NSLock()
    let ttl: TimeInterval

    init(ttl: TimeInterval = 300) { self.ttl = ttl }

    func entries(for path: String, now: Date = Date()) -> [FsEntry]? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = store[path], hit.expiry > now else { return nil }
        return hit.entries
    }

    func store(_ entries: [FsEntry], for path: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        store[path] = (expiry: now.addingTimeInterval(ttl), entries: entries)
    }

    /// Drops `path` and its parent directory: a create/delete/rename in a
    /// folder changes the parent's listing, not just the child's.
    func invalidate(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        store.removeValue(forKey: path)
        let parent = (path as NSString).deletingLastPathComponent
        store.removeValue(forKey: parent.isEmpty ? "/" : parent)
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        store.removeAll()
    }
}
