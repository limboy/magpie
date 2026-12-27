import UIKit

/// Decoded covers, in the sizes they're shown at. Library covers come from `Covers` on disk;
/// those of radio songs come from the network and are only kept in memory.
final class ImageCache {
    static let shared = ImageCache()

    nonisolated private final class Key: NSObject {
        let cover: Cover
        init(_ cover: Cover) { self.cover = cover }
        override var hash: Int { cover.hashValue }
        override func isEqual(_ other: Any?) -> Bool { (other as? Key)?.cover == cover }
    }

    private let memory = NSCache<Key, UIImage>()
    private var inFlight: [Cover: Task<UIImage?, Never>] = [:]
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    init() {
        memory.totalCostLimit = 150 << 20   // bytes; grid covers are over 1 MB each
    }

    func cached(_ cover: Cover?) -> UIImage? {
        cover.flatMap { memory.object(forKey: Key($0)) }
    }

    func image(for cover: Cover?) async -> UIImage? {
        guard let cover else { return nil }
        if let hit = cached(cover) { return hit }
        if let task = inFlight[cover] { return await task.value }
        let task = Task { [session] in await Self.load(cover, session) }
        inFlight[cover] = task
        let image = await task.value
        inFlight[cover] = nil
        if let image { memory.setObject(image, forKey: Key(cover), cost: Int(image.size.width * image.scale * image.size.height * image.scale) * 4) }
        return image
    }

    @concurrent private static func load(_ cover: Cover, _ session: URLSession) async -> UIImage? {
        if cover.source.isFileURL {
            guard let source = CGImageSourceCreateWithURL(cover.source as CFURL, nil) else { return nil }
            return Covers.thumbnail(source, pixels: cover.pixels).map(UIImage.init(cgImage:))
        }
        guard let (data, response) = try? await session.data(from: cover.url),
              (response as? HTTPURLResponse)?.statusCode == 200, let image = UIImage(data: data) else { return nil }
        return image.preparingForDisplay() ?? image
    }
}
