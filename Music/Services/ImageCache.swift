import UIKit

/// Artwork cache: decoded images in memory, original bytes on disk.
///
/// The disk copy lives in Application Support/Artwork (not Caches), so iOS won't purge it
/// and covers keep showing offline. Files are named after the record, cover file and thumb
/// size; a replaced cover gets a new PocketBase file name, so entries never go stale.
final class ImageCache {
    static let shared = ImageCache()

    private let memory = NSCache<NSURL, UIImage>()
    private var inFlight: [URL: Task<UIImage?, Never>] = [:]
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil   // we keep our own copy on disk
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    private let directory: URL = {
        var dir = URL.applicationSupportDirectory.appending(path: "Artwork", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }()

    /// Thumb sizes the app asks for, largest first. Used to fall back to another size offline.
    private static let sizes = ["600x600", "400x400", "100x100"]

    init() {
        memory.countLimit = 300
    }

    func cached(_ url: URL?) -> UIImage? {
        guard let url else { return nil }
        return memory.object(forKey: url as NSURL)
    }

    /// `keep` stores the image on disk even if it isn't one of the library's own covers.
    func image(for url: URL?, keep: Bool = false) async -> UIImage? {
        guard let url else { return nil }
        let mustStore = keep && !hasOnDisk(url)
        if !mustStore {
            if let hit = memory.object(forKey: url as NSURL) { return hit }
            if let task = inFlight[url] { return await task.value }
        }

        let session = self.session
        // Covers of radio songs stay in memory unless the song is saved: nothing else would clear them from disk.
        let keep = keep || url.host() == PocketBase.base.host()
        let exact = diskURL(for: url, thumb: Self.thumb(of: url))
        let fallbacks = Self.sizes.filter { $0 != Self.thumb(of: url) }.map { diskURL(for: url, thumb: $0) }
            + [diskURL(for: url, thumb: nil)]

        let task = Task<UIImage?, Never> {
            await Task.detached(priority: .userInitiated) { () -> UIImage? in
                // 1. Exact size already on disk.
                if let data = try? Data(contentsOf: exact), let image = UIImage(data: data) {
                    return image.preparingForDisplay() ?? image
                }
                // 2. Network, then persist.
                if let (data, response) = try? await session.data(from: url),
                   let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                   let image = UIImage(data: data) {
                    if keep { try? data.write(to: exact, options: .atomic) }
                    return image.preparingForDisplay() ?? image
                }
                // 3. Offline: any other size of the same cover beats a placeholder.
                for file in fallbacks {
                    if let data = try? Data(contentsOf: file), let image = UIImage(data: data) {
                        return image.preparingForDisplay() ?? image
                    }
                }
                return nil
            }.value
        }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        if let image { memory.setObject(image, forKey: url as NSURL) }
        return image
    }

    /// Fetch every size of a cover so it's available offline.
    func prefetch(_ urls: [URL?]) async {
        for url in urls { _ = await image(for: url, keep: true) }
    }

    /// Delete covers that no longer belong to anything in the library.
    func removeFromDisk(_ urls: [URL?]) {
        for case let url? in urls {
            try? FileManager.default.removeItem(at: diskURL(for: url, thumb: Self.thumb(of: url)))
        }
    }

    func hasOnDisk(_ url: URL?) -> Bool {
        guard let url else { return true }
        return FileManager.default.fileExists(atPath: diskURL(for: url, thumb: Self.thumb(of: url)).path)
    }

    // MARK: Keys

    private static func thumb(of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "thumb" }?.value
    }

    /// …/api/files/<collection>/<recordID>/<file>?thumb=WxH  →  <recordID>_<file>_<WxH>
    private func diskURL(for url: URL, thumb: String?) -> URL {
        let parts = url.pathComponents.suffix(2).joined(separator: "_")
        let name = [parts, thumb ?? "full"].joined(separator: "_")
            .replacingOccurrences(of: "/", with: "_")
        return directory.appending(path: name)
    }
}
