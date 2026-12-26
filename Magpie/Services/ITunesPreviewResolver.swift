import Foundation

/// Built-in keyless track resolver backed by Apple's iTunes Search API.
/// Yields 30-second AAC previews with high-resolution artwork and serves both
/// as a fallback preview source and a self-contained test bed for remote playback.
actor ITunesPreviewResolver: TrackResolver {
    static let resolverID = "itunes-preview"

    let id = ITunesPreviewResolver.resolverID
    let displayName = "iTunes Preview"

    private struct SearchResponse: Decodable {
        let results: [Item]
    }

    private struct Item: Decodable {
        let trackId: Int?
        let trackName: String?
        let artistName: String?
        let collectionName: String?
        let previewUrl: String?
        let artworkUrl100: String?
        let trackViewUrl: String?
    }

    private static let previewDuration: TimeInterval = 30
    private static let streamTTL: TimeInterval = 30 * 60

    private var previewURLs: [String: URL] = [:]

    func search(_ candidate: TrackCandidate) async throws -> [ResolverMatch] {
        let term = [candidate.artist, candidate.title]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !term.isEmpty else { return [] }
        let items = try await fetch(endpoint: "search", queryItems: [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "10"),
        ])
        return convert(items)
    }

    func resolveStream(externalID: String) async throws -> ResolvedStream {
        if let cached = previewURLs[externalID] {
            return ResolvedStream(
                url: cached,
                contentType: "audio/mp4",
                expiresAt: Date().addingTimeInterval(Self.streamTTL)
            )
        }
        let items = try await fetch(endpoint: "lookup", queryItems: [
            URLQueryItem(name: "id", value: externalID),
            URLQueryItem(name: "entity", value: "song"),
        ])
        guard let item = items.first(where: { $0.trackId.map(String.init) == externalID }) ?? items.first,
              let urlString = item.previewUrl,
              let url = URL(string: urlString) else {
            throw ResolverError.trackNotFound
        }
        previewURLs[externalID] = url
        return ResolvedStream(
            url: url,
            contentType: "audio/mp4",
            expiresAt: Date().addingTimeInterval(Self.streamTTL)
        )
    }

    /// Fetches a small queue of 30s previews related to `seed` (by artist, falling
    /// back to title) so remote queue playback can be exercised end-to-end.
    func relatedPreviews(for seed: Track, limit: Int = 8) async throws -> [RemoteTrackMeta] {
        let artist = seed.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = seed.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let term = !artist.isEmpty ? artist : title
        guard !term.isEmpty else { return [] }

        let items = try await fetch(endpoint: "search", queryItems: [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: String(max(limit * 3, 20))),
        ])
        let matches = convert(items)
        var seen = Set<String>()
        var results: [RemoteTrackMeta] = []
        let seedTitle = title.lowercased()

        // Prefer distinct songs first; fall back to including the seed song if needed.
        let ordered = matches.filter { $0.title.lowercased() != seedTitle }
            + matches.filter { $0.title.lowercased() == seedTitle }
        for match in ordered {
            let dedupeKey = "\(match.artist.lowercased())|\(match.title.lowercased())"
            guard seen.insert(dedupeKey).inserted else { continue }
            results.append(RemoteTrackMeta(resolverID: id, match: match))
            if results.count >= limit { break }
        }
        return results
    }

    // MARK: Internals

    private func convert(_ items: [Item]) -> [ResolverMatch] {
        var matches: [ResolverMatch] = []
        for item in items {
            guard let trackId = item.trackId,
                  let title = item.trackName?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  let previewString = item.previewUrl, let previewURL = URL(string: previewString) else {
                continue
            }
            let externalID = String(trackId)
            previewURLs[externalID] = previewURL
            let artworkURL = item.artworkUrl100
                .map { $0.replacingOccurrences(of: "100x100bb", with: "600x600bb") }
                .flatMap(URL.init(string:))
            matches.append(ResolverMatch(
                externalID: externalID,
                title: title,
                artist: item.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                album: item.collectionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                duration: Self.previewDuration,
                artworkURL: artworkURL,
                externalPageURL: item.trackViewUrl.flatMap(URL.init(string:)),
                isPreview: true
            ))
        }
        return matches
    }

    private func fetch(endpoint: String, queryItems: [URLQueryItem]) async throws -> [Item] {
        var components = URLComponents(string: "https://itunes.apple.com/\(endpoint)")!
        components.queryItems = queryItems
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 12
        request.setValue("Magpie (https://github.com/limboy/magpie)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ResolverError.invalidResponse
        }
        return try JSONDecoder().decode(SearchResponse.self, from: data).results
    }
}
