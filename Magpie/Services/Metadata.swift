import AVFoundation
import AppKit
import ImageIO

/// CGImage is immutable, so handing it across actors is safe.
nonisolated struct SendableImage: @unchecked Sendable {
    let cgImage: CGImage
}

nonisolated struct RGB: Sendable, Equatable {
    var r: Double, g: Double, b: Double
}

nonisolated enum MetadataReader {
    @concurrent static func read(path: String) async -> CachedTrack {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        var track = Track.placeholder(path: path)
        if let (metadata, duration) = try? await asset.load(.commonMetadata, .duration) {
            if duration.seconds.isFinite { track.duration = duration.seconds }
            if let title = await string(metadata, .commonIdentifierTitle) { track.title = title }
            if let artist = await string(metadata, .commonIdentifierArtist) { track.artist = artist }
            if let album = await string(metadata, .commonIdentifierAlbumName) { track.album = album }
        }
        // Failed reads must never keep a file from playing; it's just not a book then.
        // Keep a failed chapter read unresolved so a later refresh retries it.
        track.chapters = AudioFiles.mayHaveChapters(path) ? (try? await ChapterReader.read(asset)) : []
        return CachedTrack(track: track, modified: AudioFiles.modificationDate(path) ?? .distantPast)
    }

    private static func string(_ items: [AVMetadataItem], _ identifier: AVMetadataIdentifier) async -> String? {
        guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier).first,
              let value = try? await item.load(.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value != "Unknown"
        else { return nil }
        return value
    }

    /// Paths whose cached metadata is missing or older than the file on disk.
    /// `known` leaves out entries cached before chapters were read.
    @concurrent static func stale(_ paths: [String], known: [String: Date]) async -> [String] {
        paths.filter { path in
            guard let cached = known[path] else { return true }
            guard let modified = AudioFiles.modificationDate(path) else { return false }
            return modified > cached
        }
    }

    // MARK: Artwork

    private static let folderArtNames = ["cover", "folder", "front", "album", "artwork"]
    private static let folderArtExtensions = ["jpg", "jpeg", "png", "webp"]

    @concurrent static func artwork(path: String, maxPixel: Int) async -> SendableImage? {
        guard let data = await artworkData(path: ChapterID.file(path)) else { return nil }
        return thumbnail(data, maxPixel: maxPixel)
    }

    @concurrent static func artwork(url: URL, headers: [String: String] = [:], maxPixel: Int) async -> SendableImage? {
        guard let data = await remoteArtworkData(url: url, headers: headers) else { return nil }
        return thumbnail(data, maxPixel: maxPixel)
    }

    private static let maxRemoteArtworkBytes = 10 * 1024 * 1024

    private static func remoteArtworkData(url: URL, headers: [String: String]) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              !data.isEmpty, data.count <= maxRemoteArtworkBytes else {
            return nil
        }
        return data
    }

    private static func artworkData(path: String) async -> Data? {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        if let metadata = try? await asset.load(.commonMetadata),
           let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork).first,
           let data = try? await item.load(.dataValue) {
            return data
        }
        // Fall back to a cover image sitting next to the file, common for FLAC rips.
        let folder = (path as NSString).deletingLastPathComponent
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        let cover = files.first { file in
            let name = (file as NSString).deletingPathExtension.lowercased()
            let ext = (file as NSString).pathExtension.lowercased()
            return folderArtNames.contains(name) && folderArtExtensions.contains(ext)
        }
        return cover.flatMap { try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent($0)) }
    }

    private static func thumbnail(_ data: Data, maxPixel: Int) -> SendableImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(SendableImage.init)
    }

    /// A 3×3 grid of colours sampled from the artwork, tuned to sit behind white text.
    @concurrent static func palette(path: String) async -> [RGB]? {
        guard let image = await artwork(path: path, maxPixel: 64)?.cgImage else { return nil }
        return samplePalette(from: image)
    }

    @concurrent static func palette(url: URL, headers: [String: String] = [:]) async -> [RGB]? {
        guard let image = await artwork(url: url, headers: headers, maxPixel: 64)?.cgImage else { return nil }
        return samplePalette(from: image)
    }

    private static func samplePalette(from image: CGImage) -> [RGB]? {
        let side = 3
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        return (0..<side * side).map { i in
            let color = NSColor(
                srgbRed: CGFloat(pixels[i * 4]) / 255, green: CGFloat(pixels[i * 4 + 1]) / 255,
                blue: CGFloat(pixels[i * 4 + 2]) / 255, alpha: 1
            )
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            let tuned = NSColor(
                hue: h, saturation: min(1, s * 1.25), brightness: min(0.66, max(0.3, b * 0.9)), alpha: 1
            ).usingColorSpace(.sRGB)!
            return RGB(r: tuned.redComponent, g: tuned.greenComponent, b: tuned.blueComponent)
        }
    }
}

/// Decoded artwork, shared by every view that shows the same file.
@Observable
final class ArtworkCache {
    static let shared = ArtworkCache()

    /// Bumped when a file changes on disk, so views showing it reload.
    private(set) var generations: [String: Int] = [:]
    /// Resolves remote artwork URL + headers for transient remote track IDs.
    @ObservationIgnored var remoteMetadata: ((String) -> RemoteTrackMeta?)?

    @ObservationIgnored private let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        // Decoded pixels, about 64 MB: plenty for the visible rows and the player.
        cache.totalCostLimit = 64 << 20
        return cache
    }()
    @ObservationIgnored private var palettes: [String: [RGB]] = [:]
    @ObservationIgnored private var inflight: [String: Task<NSImage?, Never>] = [:]
    @ObservationIgnored private var inflightPalettes: [String: Task<[RGB]?, Never>] = [:]
    /// Files found without artwork, and when. Looked at again after a while:
    /// a file still downloading, or a cover image added later, may have some.
    @ObservationIgnored private var missing: [String: Date] = [:]
    private static let missingRetry: TimeInterval = 5 * 60

    private func isMissing(_ path: String) -> Bool {
        guard let since = missing[path] else { return false }
        if Date().timeIntervalSince(since) < Self.missingRetry { return true }
        missing[path] = nil
        return false
    }

    // A book's chapters all share its artwork.
    func generation(_ path: String) -> Int { generations[ChapterID.file(path)] ?? 0 }

    private func key(_ path: String, _ maxPixel: Int) -> String {
        "\(path)#\(maxPixel)#\(generation(path))"
    }

    func cached(_ path: String, maxPixel: Int) -> NSImage? {
        images.object(forKey: key(ChapterID.file(path), maxPixel) as NSString)
    }

    func image(_ path: String, maxPixel: Int) async -> NSImage? {
        let path = RemoteTrackID.isRemote(path) ? path : ChapterID.file(path)
        let remote = RemoteTrackID.isRemote(path) ? remoteMetadata?(path) : nil
        return await loadImage(path: path, remote: remote, maxPixel: maxPixel)
    }

    /// Loads and caches artwork for a `RemoteTrackMeta` directly, without requiring
    /// it to remain registered in `EphemeralTrackStore`.
    func image(for meta: RemoteTrackMeta, maxPixel: Int) async -> NSImage? {
        await loadImage(path: meta.id, remote: meta, maxPixel: maxPixel)
    }

    private func loadImage(path: String, remote: RemoteTrackMeta?, maxPixel: Int) async -> NSImage? {
        let key = key(path, maxPixel)
        if let image = images.object(forKey: key as NSString) { return image }
        if isMissing(path) { return nil }
        if let task = inflight[key] { return await task.value }

        let task = Task<NSImage?, Never> {
            let art: SendableImage?
            if RemoteTrackID.isRemote(path) {
                guard let url = remote?.artworkURL else { return nil }
                art = await MetadataReader.artwork(url: url, headers: remote?.artworkHeaders ?? [:], maxPixel: maxPixel)
            } else {
                art = await MetadataReader.artwork(path: path, maxPixel: maxPixel)
            }
            return art.map { NSImage(cgImage: $0.cgImage, size: .zero) }
        }
        inflight[key] = task
        let image = await task.value
        inflight[key] = nil
        if let image {
            let cost = image.representations.first.map { $0.pixelsWide * $0.pixelsHigh * 4 } ?? 0
            images.setObject(image, forKey: key as NSString, cost: cost)
        } else if !RemoteTrackID.isRemote(path) || remote != nil {
            missing[path] = Date()
        }
        return image
    }

    func cachedPalette(_ path: String) -> [RGB]? { palettes[RemoteTrackID.isRemote(path) ? path : ChapterID.file(path)] }

    func palette(_ path: String) async -> [RGB]? {
        let path = RemoteTrackID.isRemote(path) ? path : ChapterID.file(path)
        if let palette = palettes[path] { return palette }
        if isMissing(path) { return nil }
        // The player starting a track and the backdrop appearing both ask at once.
        if let task = inflightPalettes[path] { return await task.value }
        let remote = RemoteTrackID.isRemote(path) ? remoteMetadata?(path) : nil
        let task = Task<[RGB]?, Never> {
            if RemoteTrackID.isRemote(path) {
                guard let url = remote?.artworkURL else { return nil }
                return await MetadataReader.palette(url: url, headers: remote?.artworkHeaders ?? [:])
            }
            return await MetadataReader.palette(path: path)
        }
        inflightPalettes[path] = task
        let palette = await task.value
        inflightPalettes[path] = nil
        if let palette { palettes[path] = palette }
        return palette
    }

    /// Drops everything known about files that changed on disk.
    func invalidate(_ paths: some Sequence<String>) {
        for path in paths {
            missing[path] = nil
            palettes[path] = nil
            generations[path, default: 0] += 1
        }
    }
}
