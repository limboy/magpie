import Foundation

nonisolated enum SidebarItem: Hashable, Codable, Sendable {
    case favorites
    case collection(UUID)
    /// A folder inside a collection's folders, by its path.
    case folder(UUID, String)

    var collectionID: UUID? {
        switch self {
        case .favorites: nil
        case .collection(let id), .folder(let id, _): id
        }
    }
}

/// A named group of audio files. Folders are watched: rescanning picks up new
/// files inside them, minus anything the user removed explicitly.
nonisolated struct LibraryCollection: Identifiable, Hashable, Codable, Sendable {
    var id = UUID()
    var name: String
    var folders: [String] = []
    var items: [String] = []
    var addedAt: [String: Date] = [:]
    var excluded: Set<String> = []

    init(id: UUID = UUID(), name: String, folders: [String] = [], items: [String] = [],
         addedAt: [String: Date] = [:], excluded: Set<String> = []) {
        self.id = id
        self.name = name
        self.folders = folders
        self.items = items
        self.addedAt = addedAt
        self.excluded = excluded
    }

    // Fields missing from an older (or newer) file take their defaults,
    // rather than failing the whole library.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Collection"
        folders = try container.decodeIfPresent([String].self, forKey: .folders) ?? []
        items = try container.decodeIfPresent([String].self, forKey: .items) ?? []
        addedAt = try container.decodeIfPresent([String: Date].self, forKey: .addedAt) ?? [:]
        excluded = try container.decodeIfPresent(Set<String>.self, forKey: .excluded) ?? []
    }

    /// The items inside a folder, at any depth, in collection order.
    func items(in folder: String) -> [String] {
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        return items.filter { $0.hasPrefix(prefix) }
    }

    /// The folders that hold its items, as a tree. With one folder, its
    /// subfolders are the top level; with several, each folder is.
    var folderTree: [FolderNode] {
        guard !folders.isEmpty else { return [] }
        var children: [String: Set<String>] = [:]
        for item in items {
            guard let root = folders.first(where: { item.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) else { continue }
            var folder = (item as NSString).deletingLastPathComponent
            // Walk up to the root; once a link is known, so are those above it.
            while folder.count > root.count {
                let parent = (folder as NSString).deletingLastPathComponent
                guard children[parent, default: []].insert(folder).inserted else { break }
                folder = parent
            }
        }
        func nodes(under folder: String) -> [FolderNode] {
            (children[folder] ?? [])
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .map { FolderNode(path: $0, children: nodes(under: $0)) }
        }
        if folders.count == 1 { return nodes(under: folders[0]) }
        return folders.map { FolderNode(path: $0, children: nodes(under: $0)) }
    }
}

nonisolated struct FolderNode: Identifiable, Hashable, Sendable {
    let path: String
    let children: [FolderNode]

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
}

nonisolated struct LibrarySnapshot: Codable, Sendable {
    var collections: [LibraryCollection] = []
    var selection: SidebarItem?
    var favorites: Set<String> = []
    var playCounts: [String: Int] = [:]
    /// Only read, from files saved before playback moved to its own file.
    var positions: [String: Double]?
    var lastTrackPath: String?

    init(collections: [LibraryCollection], selection: SidebarItem?, favorites: Set<String>, playCounts: [String: Int]) {
        self.collections = collections
        self.selection = selection
        self.favorites = favorites
        self.playCounts = playCounts
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        collections = try container.decodeIfPresent([LibraryCollection].self, forKey: .collections) ?? []
        // A selection this version doesn't know isn't worth losing the library over.
        selection = try? container.decodeIfPresent(SidebarItem.self, forKey: .selection)
        favorites = try container.decodeIfPresent(Set<String>.self, forKey: .favorites) ?? []
        playCounts = try container.decodeIfPresent([String: Int].self, forKey: .playCounts) ?? [:]
        positions = try container.decodeIfPresent([String: Double].self, forKey: .positions)
        lastTrackPath = try container.decodeIfPresent(String.self, forKey: .lastTrackPath)
    }
}

/// Where playback is: written every few seconds while playing, so kept apart
/// from the (much larger) library.
nonisolated struct PlaybackSnapshot: Codable, Sendable {
    var positions: [String: Double] = [:]
    var lastTrackPath: String?

    init(positions: [String: Double], lastTrackPath: String?) {
        self.positions = positions
        self.lastTrackPath = lastTrackPath
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        positions = try container.decodeIfPresent([String: Double].self, forKey: .positions) ?? [:]
        lastTrackPath = try container.decodeIfPresent(String.self, forKey: .lastTrackPath)
    }
}

nonisolated struct CachedTrack: Codable, Sendable {
    var track: Track
    var modified: Date
}

/// A song in Up Next. The same song can be queued more than once.
nonisolated struct QueueEntry: Identifiable, Hashable, Sendable {
    let id = UUID()
    let path: String
}

nonisolated enum RepeatMode: String, Codable, Sendable {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }

    var symbol: String { self == .one ? "repeat.1" : "repeat" }
}

enum DisplayMode: Hashable {
    case list, player

    var minimumSize: CGSize {
        CGSize(width: self == .list ? LibraryLayout.songsMinimumWidth : 360, height: 520)
    }
}

enum SortKey: String, CaseIterable, Identifiable {
    case order, title, artist, album, duration, plays, added

    var id: Self { self }

    var title: String {
        switch self {
        case .order: "Collection Order"
        case .title: "Title"
        case .artist: "Artist"
        case .album: "Album"
        case .duration: "Time"
        case .plays: "Plays"
        case .added: "Date Added"
        }
    }
}

/// Which fields the song list's search looks in.
enum SearchScope: String, CaseIterable, Identifiable {
    case all, title, artist, album

    var id: Self { self }

    var title: String {
        switch self {
        case .all: "All"
        case .title: "Title"
        case .artist: "Artist"
        case .album: "Album"
        }
    }

    var placeholder: String {
        switch self {
        case .all: "Find in Songs"
        case .title: "Find Titles"
        case .artist: "Find Artists"
        case .album: "Find Albums"
        }
    }

    func matches(_ track: Track, _ query: String) -> Bool {
        switch self {
        case .all:
            track.title.localizedStandardContains(query) || track.artist.localizedStandardContains(query)
                || track.album.localizedStandardContains(query)
        case .title: track.title.localizedStandardContains(query)
        case .artist: track.artist.localizedStandardContains(query)
        case .album: track.album.localizedStandardContains(query)
        }
    }
}
