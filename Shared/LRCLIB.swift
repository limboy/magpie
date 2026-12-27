import Foundation

/// Looks lyrics up on LRCLIB (https://lrclib.net), which is free and needs no key.
nonisolated struct LRCLIB: Sendable {
    struct Record: Codable, Sendable {
        var syncedLyrics: String?
        var plainLyrics: String?
        var duration: Double?
    }

    enum Answer: Sendable {
        case found(Record)
        case notFound
        /// The network or LRCLIB failed; worth asking again later.
        case failed
    }

    let userAgent: String
    /// Whether lyrics without times are of no use.
    var syncedOnly = false
    /// How far a search result's length may be from the song's, in seconds.
    var durationTolerance: Double = 5
    var session = URLSession.shared

    /// Leave `duration` nil when it isn't known.
    func find(title: String, artist: String, album: String, duration: TimeInterval?) async -> Answer {
        // 1. Exact match: best quality when artist and title are both known.
        if !artist.isEmpty {
            var items = [
                URLQueryItem(name: "artist_name", value: artist),
                URLQueryItem(name: "track_name", value: title),
            ]
            if !album.isEmpty { items.append(URLQueryItem(name: "album_name", value: album)) }
            if let duration { items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
            switch await request(Record.self, path: "get", items: items) {
            case .success(let record?) where isUsable(record): return .found(record)
            case .success: break
            case .failure: return .failed
            }
        }

        // 2. Fuzzy search, preferring synced lyrics with the closest duration.
        // With no artist the title is often just the file name; only a
        // matching length makes a result believable, so don't guess without one.
        if artist.isEmpty && duration == nil { return .notFound }
        var items = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty { items.append(URLQueryItem(name: "artist_name", value: artist)) }
        switch await request([Record].self, path: "search", items: items) {
        case .success(let records):
            let best = (records ?? [])
                .filter(isUsable)
                .filter { record in
                    // Another song of the same name runs a different length.
                    guard let duration, let length = record.duration else { return !artist.isEmpty }
                    return abs(length - duration) <= durationTolerance
                }
                .min { a, b in
                    if isSynced(a) != isSynced(b) { return isSynced(a) }
                    guard let duration else { return false }
                    return abs((a.duration ?? 0) - duration) < abs((b.duration ?? 0) - duration)
                }
            return best.map(Answer.found) ?? .notFound
        case .failure:
            return .failed
        }
    }

    private func isSynced(_ record: Record) -> Bool { !(record.syncedLyrics ?? "").isEmpty }

    private func isUsable(_ record: Record) -> Bool {
        isSynced(record) || (!syncedOnly && !(record.plainLyrics ?? "").isEmpty)
    }

    /// `.success(nil)` is a definitive "not found"; `.failure` is a transient error.
    private func request<T: Decodable>(_ type: T.Type, path: String, items: [URLQueryItem]) async -> Result<T?, Error> {
        var components = URLComponents(string: "https://lrclib.net/api/\(path)")!
        components.queryItems = items
        var request = URLRequest(url: components.url!)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            // 400 is a query LRCLIB can't use, which asking again won't change.
            if status == 404 || status == 400 { return .success(nil) }
            guard (200..<300).contains(status) else { return .failure(URLError(.badServerResponse)) }
            return .success(try? JSONDecoder().decode(type, from: data))
        } catch {
            return .failure(error)
        }
    }
}
