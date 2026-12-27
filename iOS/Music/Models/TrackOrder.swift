import Foundation

/// How the songs in each folder tab are sorted.
nonisolated struct TrackOrder: Equatable, Sendable {
    enum Key: String, CaseIterable, Identifiable, Sendable {
        /// Newest first, with deeper folders kept together and in the order of their file names.
        case standard
        case title, artist, album, duration, added

        var id: Self { self }

        var title: String {
            switch self {
            case .standard: "Default"
            case .title: "Title"
            case .artist: "Artist"
            case .album: "Album"
            case .duration: "Time"
            case .added: "Date Added"
            }
        }

        /// The direction most useful to start with.
        var startsAscending: Bool { self != .added }

        func directionTitle(ascending: Bool) -> String {
            switch self {
            case .standard, .title, .artist, .album: ascending ? "A to Z" : "Z to A"
            case .duration: ascending ? "Shortest First" : "Longest First"
            case .added: ascending ? "Oldest First" : "Newest First"
            }
        }
    }

    var key = Key.standard
    var ascending = true

    /// Songs that lack what's sorted by come last in either direction. Equal ones stay together by album
    /// and file, so that an artist's albums keep their track order.
    func sorted(_ tracks: [Track], added: (Track) -> Date) -> [Track] {
        switch key {
        case .standard: tracks
        case .title: sorted(tracks, by: \.title, isMissing: \.isEmpty, compare: Self.compare)
        case .artist: sorted(tracks, by: \.artist, isMissing: \.isEmpty, compare: Self.compare)
        case .album: sorted(tracks, by: \.album, isMissing: \.isEmpty, compare: Self.compare)
        case .duration: sorted(tracks, by: \.seconds, isMissing: { $0 <= 0 }, compare: Self.compare)
        case .added: sorted(tracks, by: added, isMissing: { $0 == .distantPast }, compare: Self.compare)
        }
    }

    private func sorted<Value>(_ tracks: [Track], by value: (Track) -> Value, isMissing: (Value) -> Bool,
                               compare: (Value, Value) -> ComparisonResult) -> [Track] {
        tracks.map { (track: $0, value: value($0)) }.sorted { a, b in
            let missing = (isMissing(a.value), isMissing(b.value))
            if missing.0 != missing.1 { return missing.1 }
            if !missing.0 {
                let result = compare(a.value, b.value)
                if result != .orderedSame { return result == (ascending ? .orderedAscending : .orderedDescending) }
            }
            let albums = Self.compare(a.track.album, b.track.album)
            if albums != .orderedSame { return albums == .orderedAscending }
            // The ID is the file's path.
            let files = Self.compare(a.track.id, b.track.id)
            return files == .orderedSame ? a.track.id < b.track.id : files == .orderedAscending
        }.map(\.track)
    }

    /// Like `localizedStandardCompare`, but an artist written in different case is still the same one.
    private static func compare(_ a: String, _ b: String) -> ComparisonResult {
        a.compare(b, options: [.caseInsensitive, .widthInsensitive, .numeric], locale: locale)
    }

    /// The app is in English, and so is `Locale.current`, whatever the phone's language. That would leave
    /// Chinese names in no recognizable order, so whoever reads Chinese gets them by pinyin or stroke.
    private static let locale = Locale.preferredLanguages.first { $0.hasPrefix("zh") }.map(Locale.init(identifier:)) ?? .current

    private static func compare<Value: Comparable>(_ a: Value, _ b: Value) -> ComparisonResult {
        a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
    }
}

nonisolated extension TrackOrder {
    private static let keyKey = "librarySortKey"
    private static let ascendingKey = "librarySortAscending"

    /// The order chosen last time.
    static var saved: TrackOrder {
        let defaults = UserDefaults.standard
        guard let key = defaults.string(forKey: keyKey).flatMap(Key.init) else { return TrackOrder() }
        return TrackOrder(key: key, ascending: defaults.object(forKey: ascendingKey) as? Bool ?? key.startsAscending)
    }

    func save() {
        UserDefaults.standard.set(key.rawValue, forKey: Self.keyKey)
        UserDefaults.standard.set(ascending, forKey: Self.ascendingKey)
    }
}
