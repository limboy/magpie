import Foundation

/// Finds the audio files in a chosen folder, and tells which of them iCloud has yet to download.
nonisolated enum FolderScanner {
    struct File: Sendable {
        let folders: [String]
        let name: String
        let size: Int
        let modified: Date
        let added: Date
        let cloud: Cloud
    }

    enum Cloud: Codable, Sendable {
        case notInCloud        // in a folder that only exists on this phone
        case downloaded
        case remote(requested: Bool)

        var isLocal: Bool { if case .remote = self { false } else { true } }
    }

    struct Result: Sendable {
        var files: [File] = []
        /// Folders that couldn't be listed, so nothing can be said about what's in them.
        var unreadable: [[String]] = []
    }

    static let audioExtensions: Set<String> = [
        "mp3", "m4a", "m4b", "aac", "alac", "flac", "wav", "aif", "aiff", "aifc", "caf", "mp4",
    ]

    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey,
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
        .ubiquitousItemDownloadRequestedKey,
    ]

    /// Throws if the chosen folder itself can't be read, so that it's never mistaken for an empty one.
    @concurrent static func scan(_ root: URL) async throws -> Result {
        var result = Result()
        var pending: [[String]] = [[]]
        while let folders = pending.popLast() {
            try Task.checkCancellation()
            let directory = folders.reduce(root) { $0.appending(path: $1, directoryHint: .isDirectory) }
            let items: [URL]
            do {
                items = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            } catch {
                if folders.isEmpty { throw error }
                result.unreadable.append(folders)
                continue
            }
            for item in items {
                guard let name = realName(item.lastPathComponent) else { continue }
                let values = try? item.resourceValues(forKeys: keys)
                if values?.isDirectory == true {
                    if values?.isPackage != true { pending.append(folders + [name]) }
                } else if let file = file(item, name: name, in: folders, values: values) {
                    result.files.append(file)
                }
            }
        }
        return result
    }

    /// A single file, e.g. one that was just added.
    static func file(at url: URL, in folders: [String]) -> File? {
        var url = url
        url.removeAllCachedResourceValues()
        return file(url, name: url.lastPathComponent, in: folders, values: try? url.resourceValues(forKeys: keys))
    }

    static func cloudState(of url: URL) -> Cloud {
        var url = url
        url.removeAllCachedResourceValues()
        return cloud(url, name: url.lastPathComponent, try? url.resourceValues(forKeys: keys))
    }

    private static func file(_ url: URL, name: String, in folders: [String], values: URLResourceValues?) -> File? {
        guard audioExtensions.contains((name as NSString).pathExtension.lowercased()) else { return nil }
        let modified = values?.contentModificationDate ?? .distantPast
        return File(folders: folders, name: name, size: values?.fileSize ?? 0, modified: modified,
                    added: values?.creationDate ?? modified, cloud: cloud(url, name: name, values))
    }

    private static func cloud(_ url: URL, name: String, _ values: URLResourceValues?) -> Cloud {
        let status = values?.ubiquitousItemDownloadingStatus
        if status == .notDownloaded || url.lastPathComponent != name || !hasContent(url) {
            return .remote(requested: values?.ubiquitousItemDownloadRequested == true || values?.ubiquitousItemIsDownloading == true)
        }
        return values?.isUbiquitousItem == true ? .downloaded : .notInCloud
    }

    /// False if there's no file or only a stand-in for it. Opening one of those makes the system fetch the
    /// whole file, so this has to be known first.
    private static func hasContent(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) == 0
    }

    /// Nil for hidden files. iCloud may list a file it hasn't downloaded as ".Song.mp3.icloud".
    private static func realName(_ name: String) -> String? {
        guard name.hasPrefix(".") else { return name }
        guard name.hasSuffix(".icloud"), name.count > 8 else { return nil }
        return String(name.dropFirst().dropLast(7))
    }
}
