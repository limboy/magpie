import Foundation

/// A folder in the library: one the user chose, or one somewhere inside it.
nonisolated struct Location: Codable, Hashable, Sendable {
    /// The chosen folder's ID.
    let root: UUID
    /// Folder names from there down. Empty for the chosen folder itself.
    let folders: [String]
}

/// An audio file in the library, or a song Radio streams from YouTube Music.
nonisolated struct Track: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var title: String
    var artist: String
    var album: String
    var seconds: TimeInterval   // 0 until the file has been read
    var artwork: URL?           // a file on this phone, or an address on Google's image server
    /// Where the file is. For a song from Radio, where it goes if it's saved.
    var folder: Location?
    /// Nil for a song from Radio.
    var fileName: String?
    /// Known for songs from Radio, also after they've been saved as a file.
    var videoID: String?

    var isFile: Bool { fileName != nil }

    var subtitle: String {
        [artist, album].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func cover(_ pixels: Int) -> Cover? {
        artwork.map { Cover(source: $0, pixels: pixels) }
    }
}

nonisolated extension Track {
    /// A song from Radio. It belongs with the track the station started from.
    init(_ song: YouTubeSong, folder: Location?) {
        id = "yt-\(song.videoID)"
        title = song.title
        artist = song.artist
        album = song.album
        seconds = song.duration
        artwork = song.artwork
        self.folder = folder
        fileName = nil
        videoID = song.videoID
    }
}

/// Cover art at a certain size.
nonisolated struct Cover: Hashable, Sendable {
    let source: URL
    let pixels: Int

    /// Google's image server takes the size at the end of the address: …=w544-h544-l90-rj
    var url: URL {
        guard !source.isFileURL else { return source }
        let sized = source.absoluteString.replacing(/=w\d+-h\d+/, with: "=w\(pixels)-h\(pixels)")
        return URL(string: sized) ?? source
    }
}

/// What the library shows as one tab: a folder directly inside a chosen folder, with everything below it,
/// or the files that sit in the chosen folder itself.
nonisolated struct LibrarySection: Identifiable, Sendable {
    /// Files that share a folder. The heading is empty for those not in a deeper one.
    struct Group: Identifiable, Sendable {
        let heading: String
        let tracks: [Track]
        var id: String { heading }
    }

    let id: String
    let title: String
    let groups: [Group]
    let tracks: [Track]

    init(id: String, title: String, groups: [Group]) {
        self.id = id
        self.title = title
        self.groups = groups
        tracks = groups.flatMap(\.tracks)
    }
}

nonisolated extension TimeInterval {
    /// 3:07
    var clock: String {
        let v = Int(max(0, self.rounded(.down)))
        return "\(v / 60):" + String(format: "%02d", v % 60)
    }
}
