import AppKit

/// Writes each APK's own icon onto the file as a Finder custom icon.
///
/// macOS keeps a Quick Look thumbnail inside a document card, so the APK art
/// only fills a corner of the icon. A custom icon replaces the card and looks
/// like an app icon, which is how Android shows a package.
enum ApkFinderIcons {
    /// Folders checked at launch and when they change.
    static var folders: [URL] {
        let manager = FileManager.default
        return ["Downloads", "Desktop"].compactMap { name in
            manager.urls(for: .downloadsDirectory, in: .userDomainMask).first?.deletingLastPathComponent()
                .appendingPathComponent(name)
        }
    }

    /// Marks every APK in `folders` that has no custom icon yet.
    /// Returns how many files changed.
    @discardableResult
    static func stamp(folders: [URL] = ApkFinderIcons.folders, limit: Int = 300) -> Int {
        var changed = 0
        for folder in folders {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
            )) ?? []
            for file in files.filter({ $0.pathExtension.lowercased() == "apk" }).prefix(limit) {
                changed += stampIfNeeded(file) ? 1 : 0
            }
        }
        return changed
    }

    /// Renderer version stamped on each file we icon. Bump it whenever the
    /// tile rendering changes, so files stamped by an older renderer (e.g.
    /// with the letter fallback) are re-stamped instead of skipped forever.
    static let stampVersion = "4"
    static let stampVersionKey = "in.sj010.adbble.apkIconVersion"

    /// Writes the icon only when the file's stamp is missing or stale, so a
    /// rescan costs nothing and re-writing cannot loop with the watcher.
    @discardableResult
    static func stampIfNeeded(_ file: URL) -> Bool {
        if hasCustomIcon(file), stampedVersion(file) == stampVersion { return false }
        guard let metadata = try? ApkMetadata.read(url: file) else { return false }
        // Vector-only and icon-less APKs still get a tile from the renderer.
        let image = ApkIconRenderer.tile(for: metadata, size: 512)
        guard NSWorkspace.shared.setIcon(image, forFile: file.path, options: []) else { return false }
        setStampedVersion(file)
        return true
    }

    static func stampedVersion(_ file: URL) -> String? {
        let size = getxattr(file.path, stampVersionKey, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard getxattr(file.path, stampVersionKey, &buffer, size, 0, 0) == size else { return nil }
        return String(bytes: buffer.map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    static func setStampedVersion(_ file: URL) {
        let value = Array(stampVersion.utf8)
        _ = value.withUnsafeBufferPointer { buffer in
            setxattr(file.path, stampVersionKey, buffer.baseAddress, value.count, 0, 0)
        }
    }

    /// A custom icon lives in the resource-fork attribute that `setIcon` writes.
    static func hasCustomIcon(_ file: URL) -> Bool {
        let name = "com.apple.ResourceFork"
        let size = getxattr(file.path, name, nil, 0, 0, 0)
        return size > 0
    }
}

/// Watches the APK folders and stamps new files, so a download gets its icon
/// without any menu or drag.
final class ApkIconWatcher {
    private var sources: [DispatchSourceFileSystemObject] = []
    private var files: [Int32] = []
    private var pending: DispatchWorkItem?
    private let queue = DispatchQueue(label: "in.sj010.adbble.apkicons", qos: .utility)

    func start() {
        stop()
        for folder in ApkFinderIcons.folders {
            let descriptor = open(folder.path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .rename, .extend],
                queue: queue
            )
            source.setEventHandler { [weak self] in self?.schedule() }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            sources.append(source)
            files.append(descriptor)
        }
        queue.async { ApkFinderIcons.stamp() }
    }

    func stop() {
        pending?.cancel()
        pending = nil
        sources.forEach { $0.cancel() }
        sources.removeAll()
        files.removeAll()
    }

    /// Folder events arrive in bursts (download, copy, rename), so wait a moment.
    private func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { ApkFinderIcons.stamp() }
        pending = work
        queue.asyncAfter(deadline: .now() + 1.5, execute: work)
    }
}
