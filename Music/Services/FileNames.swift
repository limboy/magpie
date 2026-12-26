import Foundation

/// Reads title and artist from file names, for files that have no tags or that iCloud hasn't downloaded yet.
///
/// Some folders are named "Artist - Title", others "Title - Artist". Artists come back more often than
/// titles do, so in each folder the side with fewer different names is taken for the artist.
nonisolated struct FileNames {
    private struct Style: Hashable {
        let folder: Location
        let separator: String
    }

    private var artistFirst: [Style: Bool] = [:]

    init(_ files: [(folder: Location, name: String)]) {
        var sides: [Style: (left: Set<String>, right: Set<String>, count: Int)] = [:]
        for file in files {
            guard let separator = Self.separator(file.name) else { continue }
            let style = Style(folder: file.folder, separator: separator)
            sides[style, default: ([], [], 0)].left.insert(Self.split(file.name, separator, artistFirst: true).0.lowercased())
            sides[style]?.right.insert(Self.split(file.name, separator, artistFirst: false).1.lowercased())
            sides[style]?.count += 1
        }
        for (style, side) in sides where side.count >= 5 && side.left.count != side.right.count {
            artistFirst[style] = side.left.count < side.right.count
        }
    }

    /// The artist is empty if it can't be told from the title.
    func credit(_ name: String, in folder: Location) -> (title: String, artist: String) {
        guard let separator = Self.separator(name),
              let artistFirst = artistFirst[Style(folder: folder, separator: separator)]
        else { return ((name as NSString).deletingPathExtension, "") }
        let (left, right) = Self.split(name, separator, artistFirst: artistFirst)
        return artistFirst ? (right, left) : (left, right)
    }

    private static func separator(_ name: String) -> String? {
        [" - ", "-"].first { separator in
            let (left, right) = split(name, separator, artistFirst: true)
            return !left.isEmpty && !right.isEmpty
        }
    }

    /// Any further dashes are left to the title, which is more likely to have them.
    private static func split(_ name: String, _ separator: String, artistFirst: Bool) -> (String, String) {
        let stem = (name as NSString).deletingPathExtension
        guard let range = stem.range(of: separator, options: artistFirst ? [] : .backwards) else { return (stem, "") }
        return (stem[..<range.lowerBound].trimmingCharacters(in: .whitespaces),
                stem[range.upperBound...].trimmingCharacters(in: .whitespaces))
    }
}
