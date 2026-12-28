import AppKit
import CryptoKit
import UniformTypeIdentifiers

extension AppModel {
    static func isFolderSend(_ urls: [URL]) -> Bool {
        guard urls.count == 1, let url = urls.first else { return urls.count > 1 }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    /// Sums every leaf file so the pill's progress bar has a denominator.
    static func totalByteCount(_ urls: [URL]) async -> Int64 {
        await Task.detached(priority: .utility) {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
            var total: Int64 = 0
            for url in urls {
                let values = try? url.resourceValues(forKeys: keys)
                if values?.isDirectory == true {
                    guard let walk = FileManager.default.enumerator(
                        at: url,
                        includingPropertiesForKeys: Array(keys),
                        options: []
                    ) else { continue }
                    while let child = walk.nextObject() as? URL {
                        let childValues = try? child.resourceValues(forKeys: keys)
                        if childValues?.isRegularFile == true {
                            total += Int64(childValues?.fileSize ?? 0)
                        }
                    }
                } else {
                    total += Int64(values?.fileSize ?? 0)
                }
            }
            return total
        }.value
    }

    /// Every parent prefix of a phone folder path, shallow first, so
    /// `ensureCollection` (single-level mkdir) can build nested dests.
    static func pathLevels(_ path: String) -> [String] {
        var levels: [String] = []
        var current = ""
        for part in path.split(separator: "/") {
            current += "/" + part
            levels.append(current)
        }
        return levels.isEmpty ? ["/"] : levels
    }

    /// A single safe path component; never lets a share escape `/Download`.
    static func safeShareName(_ url: URL) -> String {
        safeFileName(url.lastPathComponent)
    }

    static func safeFileName(_ raw: String) -> String {
        var name = (raw as NSString).lastPathComponent
        if name.isEmpty || name == "." || name == ".." {
            name = "shared_file"
        }
        return name.replacingOccurrences(of: "/", with: "_")
    }

    /// The pill's Finder button: reveal the finished file or batch folder.
    @MainActor
    func revealTransferInFinder() {
        let target = transfer?.savedURL ?? lastRevealURL ?? Self.downloadsDirectory
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    /// `~/Downloads/<name>`, suffixed when that name is taken.
    static func uniqueDownloadURL(_ rawName: String) -> URL {
        uniqueURL(in: downloadsDirectory, name: rawName)
    }

    /// A path in `directory` that no file or folder holds yet, ` (2)`, ` (3)`… on a clash.
    static func uniqueURL(in directory: URL, name: String) -> URL {
        let safeName = safeFileName(name)
        var candidate = directory.appendingPathComponent(safeName)
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            candidate = directory.appendingPathComponent(next)
            index += 1
        }
        return candidate
    }

    static func makeDownloadFolder(_ name: String) throws -> URL {
        let folder = uniqueURL(in: downloadsDirectory, name: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static var downloadsDirectory: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }
}
