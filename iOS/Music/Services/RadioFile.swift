import AVFoundation

/// Turns the audio downloaded for a radio song into a proper file for the user's folder: the right
/// length, with title, artist, album and cover inside, so any other player can make sense of it.
nonisolated enum RadioFile {
    private static let address = "https://music.youtube.com/watch?v="

    /// The video ID from the comment written by `make`.
    static func videoID(in comment: String) -> String? {
        guard comment.hasPrefix(address) else { return nil }
        let id = comment.dropFirst(address.count).prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return id.isEmpty ? nil : String(id)
    }

    /// Writes the finished file to a temporary place.
    @concurrent static func make(from source: URL, for track: Track, cover: Data?) async throws -> URL {
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // YouTube's files claim to be twice as long as they are.
        let duration = try await asset.load(.duration)
        if track.seconds > 0, duration.seconds > track.seconds * 1.5 {
            session.timeRange = CMTimeRange(start: .zero, duration: CMTimeMultiplyByRatio(duration, multiplier: 1, divisor: 2))
        }
        var metadata = [
            item(.commonIdentifierTitle, track.title),
            item(.commonIdentifierArtist, track.artist),
            item(.commonIdentifierAlbumName, track.album),
            item(.iTunesMetadataUserComment, address + (track.videoID ?? "")),
        ].compactMap(\.self)
        if let cover {
            let artwork = AVMutableMetadataItem()
            artwork.identifier = .commonIdentifierArtwork
            artwork.dataType = (cover.starts(with: [0x89, 0x50]) ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG) as String
            artwork.value = cover as NSData
            metadata.append(artwork)
        }
        session.metadata = metadata
        let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        try await session.export(to: file, as: .m4a)
        return file
    }

    private static func item(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem? {
        guard !value.isEmpty else { return nil }
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value as NSString
        item.extendedLanguageTag = "und"
        return item
    }

    /// "Artist - Title.m4a", like magpie names them.
    static func name(for track: Track) -> String {
        let raw = [track.artist, track.title].filter { !$0.isEmpty }.joined(separator: " - ")
        let clean = raw.components(separatedBy: CharacterSet(charactersIn: "/:\\\0\n\r\t")).joined(separator: " ")
            .split(separator: " ").joined(separator: " ")
        var name = clean
        while name.utf8.count > 200 { name.removeLast() }   // the file system allows 255 bytes
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " ."))   // a leading dot would hide the file
        return name.isEmpty ? track.id : name
    }

    /// Moves a finished file into `folder` under a name that's still free there, and returns where it went.
    @concurrent static func move(_ file: URL, to folder: URL, name: String) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var target = folder.appending(path: "\(name).m4a")
        var number = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appending(path: "\(name) \(number).m4a")
            number += 1
        }
        var coordinationError: NSError?
        var result: Result<URL, Error>?
        NSFileCoordinator().coordinate(writingItemAt: target, options: [], error: &coordinationError) { url in
            result = Swift.Result {
                try FileManager.default.moveItem(at: file, to: url)
                return url
            }
        }
        if let coordinationError { throw coordinationError }
        return try result?.get() ?? target
    }
}
