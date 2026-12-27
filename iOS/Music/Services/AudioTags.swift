import AVFoundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// What an audio file says about itself.
nonisolated struct AudioTags: Codable, Sendable {
    var title = ""
    var artist = ""
    var album = ""
    var seconds: TimeInterval = 0
    /// File name of its cover in `Covers`.
    var cover: String?
    var videoID: String?
}

nonisolated extension AudioTags {
    /// Only for files that are on the phone: reading any other would download all of it.
    @concurrent static func read(_ url: URL) async -> AudioTags {
        var tags = AudioTags()
        let asset = AVURLAsset(url: url)
        tags.seconds = await seconds(asset)
        // Some files only tell when gone through from start to end.
        if tags.seconds == 0 { tags.seconds = await seconds(precise(url)) }

        let common = (try? await asset.load(.commonMetadata)) ?? []
        for item in common {
            switch item.commonKey {
            case .commonKeyTitle? where tags.title.isEmpty: tags.title = await text(item)
            case .commonKeyArtist? where tags.artist.isEmpty: tags.artist = await text(item)
            case .commonKeyAlbumName? where tags.album.isEmpty: tags.album = await text(item)
            case .commonKeyArtwork? where tags.cover == nil:
                if let data = try? await item.load(.dataValue) { tags.cover = Covers.store(data) }
            default: break
            }
        }

        // Songs saved from Radio keep their address, see `RadioFile`.
        if let all = try? await asset.load(.metadata),
           let comment = AVMetadataItem.metadataItems(from: all, filteredByIdentifier: .iTunesMetadataUserComment).first {
            tags.videoID = RadioFile.videoID(in: await text(comment))
        }
        return tags
    }

    /// Takes longer to open, but knows the exact length and position of everything.
    static func precise(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    }

    private static func seconds(_ asset: AVURLAsset) async -> TimeInterval {
        guard let duration = try? await asset.load(.duration), duration.seconds.isFinite else { return 0 }
        return duration.seconds
    }

    private static func text(_ item: AVMetadataItem) async -> String {
        ((try? await item.load(.stringValue)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Covers taken from audio files, scaled down. Named after their content, so an album's songs share one.
nonisolated enum Covers {
    static let directory: URL = {
        var dir = URL.applicationSupportDirectory.appending(path: "Covers", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }()

    static let size = 600

    static func url(_ name: String) -> URL { directory.appending(path: name) }

    static func store(_ data: Data) -> String? {
        let hash = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        let file = url(hash + ".jpg")
        if FileManager.default.fileExists(atPath: file.path) { return file.lastPathComponent }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = thumbnail(source, pixels: size) else { return nil }
        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination), (try? (jpeg as Data).write(to: file, options: .atomic)) != nil else { return nil }
        return file.lastPathComponent
    }

    static func thumbnail(_ source: CGImageSource, pixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }

    static func removeAll(except names: Set<String>) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where !names.contains(name) {
            try? FileManager.default.removeItem(at: url(name))
        }
    }
}
