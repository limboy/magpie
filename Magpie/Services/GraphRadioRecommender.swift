import Foundation

/// Keyless radio recommender that analyzes 1..N seed tracks (local tags +
/// artist graph), weights overlapping related artists across multiple seeds,
/// and produces an artist-diverse candidate list.
actor GraphRadioRecommender: RadioRecommender {
    private struct ArtistSearchResponse: Decodable {
        let data: [DeezerArtist]?
    }

    private struct TrackSearchResponse: Decodable {
        let data: [DeezerTrack]?
    }

    private struct DeezerArtist: Decodable, Hashable {
        let id: Int
        let name: String
    }

    private struct DeezerAlbum: Decodable {
        let title: String?
    }

    private struct DeezerTrack: Decodable {
        let id: Int?
        let title: String?
        let duration: Int?
        let artist: DeezerArtist?
        let album: DeezerAlbum?
    }

    private struct ITunesSearchResponse: Decodable {
        let results: [ITunesItem]
    }

    private struct ITunesItem: Decodable {
        let trackName: String?
        let artistName: String?
        let collectionName: String?
        let primaryGenreName: String?
        let releaseDate: String?
        let trackTimeMillis: Int?
    }

    private struct ScoredCandidate {
        let candidate: TrackCandidate
        let score: Double
        let artistKey: String
    }

    private static let maxSeedsToAnalyze = 6
    private static let userAgent = "Magpie (https://github.com/limboy/magpie)"

    private var artistCache: [String: DeezerArtist] = [:]
    private var relatedCache: [Int: [DeezerArtist]] = [:]
    private var topTracksCache: [Int: [DeezerTrack]] = [:]
    private var radioTracksCache: [Int: [DeezerTrack]] = [:]

    func recommend(
        seeds: [Track],
        excludingKeys: Set<String>,
        count: Int
    ) async throws -> RadioBatch {
        let validSeeds = selectRepresentativeSeeds(seeds)
        guard !validSeeds.isEmpty else { throw RadioError.noValidSeeds }

        let seedKeys = Set(validSeeds.map(TrackMatcher.dedupeKey))
        let blockedKeys = excludingKeys.union(seedKeys)

        // 1. Analyze local metadata (genre/year) + resolve seed artists on the graph.
        let analysis = await analyze(validSeeds)

        // 2. Gather related artists across all seed artists and reward overlaps.
        var relatedScores: [Int: (artist: DeezerArtist, score: Double, overlaps: Int)] = [:]
        let seedArtistIDs = Set(analysis.resolvedArtists.map(\.id))

        await withTaskGroup(of: (Int, [DeezerArtist]).self) { group in
            for artist in analysis.resolvedArtists {
                group.addTask {
                    let related = (try? await self.fetchRelatedArtists(artistID: artist.id)) ?? []
                    return (artist.id, related)
                }
            }
            for await (_, related) in group {
                for (rank, candidateArtist) in related.enumerated() {
                    guard !seedArtistIDs.contains(candidateArtist.id) else { continue }
                    let rankScore = max(0.2, 1.5 - Double(rank) * 0.1)
                    var entry = relatedScores[candidateArtist.id] ?? (candidateArtist, 0, 0)
                    entry.overlaps += 1
                    // Strong boost when multiple seed artists point to the same related artist.
                    entry.score += rankScore + (entry.overlaps > 1 ? 3.0 : 0)
                    relatedScores[candidateArtist.id] = entry
                }
            }
        }

        // Pick top related artists (with slight jitter on refills so stations stay fresh).
        let rankedRelated = relatedScores.values
            .sorted { ($0.score + Double.random(in: 0...0.6)) > ($1.score + Double.random(in: 0...0.6)) }
            .prefix(6)

        // 3. Collect candidate tracks from top related artists + seed artist radio streams.
        var pool: [ScoredCandidate] = []
        await withTaskGroup(of: [ScoredCandidate].self) { group in
            for entry in rankedRelated {
                group.addTask {
                    let tracks = (try? await self.fetchTopTracks(artistID: entry.artist.id)) ?? []
                    return tracks.enumerated().compactMap { rank, item in
                        Self.makeScoredCandidate(
                            from: item,
                            score: entry.score + max(0.1, 1.0 - Double(rank) * 0.12)
                        )
                    }
                }
            }
            for artist in analysis.resolvedArtists.prefix(3) {
                group.addTask {
                    let tracks = (try? await self.fetchArtistRadio(artistID: artist.id)) ?? []
                    return tracks.enumerated().compactMap { rank, item in
                        let isSeedArtist = item.artist.map { seedArtistIDs.contains($0.id) } ?? false
                        let base = isSeedArtist ? 1.2 : 2.2
                        return Self.makeScoredCandidate(
                            from: item,
                            score: base + max(0.1, 0.8 - Double(rank) * 0.05)
                        )
                    }
                }
            }
            for await batch in group {
                pool.append(contentsOf: batch)
            }
        }

        // 4. Deduplicate against seeds + history, and spread artists evenly.
        var selected = diversify(pool, blockedKeys: blockedKeys, limit: count)

        // 5. Fallback to iTunes genre/artist search if the graph yielded too few candidates.
        if selected.count < max(3, count / 2) {
            let fallback = await fetchITunesFallback(
                profile: analysis.profile,
                seeds: validSeeds,
                blockedKeys: blockedKeys.union(selected.map(TrackMatcher.dedupeKey)),
                limit: count - selected.count
            )
            selected.append(contentsOf: fallback)
        }

        guard !selected.isEmpty else { throw RadioError.noRecommendations }
        return RadioBatch(profile: analysis.profile, candidates: selected)
    }

    // MARK: Seed Analysis

    private struct SeedAnalysis {
        let profile: SeedProfile
        let resolvedArtists: [DeezerArtist]
    }

    private func selectRepresentativeSeeds(_ tracks: [Track]) -> [Track] {
        let songs = tracks.filter {
            !$0.isBook && ChapterID.parse($0.path) == nil &&
            (!$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
             !$0.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        guard songs.count > Self.maxSeedsToAnalyze else { return songs }
        // Prefer distinct artists when the user selects a large group of songs.
        var picked: [Track] = []
        var seenArtists = Set<String>()
        for song in songs {
            let key = TrackMatcher.normalizeArtist(song.artist)
            if !key.isEmpty, seenArtists.insert(key).inserted {
                picked.append(song)
                if picked.count >= Self.maxSeedsToAnalyze { return picked }
            }
        }
        for song in songs where !picked.contains(where: { $0.path == song.path }) {
            picked.append(song)
            if picked.count >= Self.maxSeedsToAnalyze { break }
        }
        return picked
    }

    private func analyze(_ seeds: [Track]) async -> SeedAnalysis {
        var genreCounts: [String: Int] = [:]
        var years: [Int] = []
        var resolvedArtists: [DeezerArtist] = []
        var seenArtistIDs = Set<Int>()

        await withTaskGroup(of: (genre: String?, year: Int?, artist: DeezerArtist?).self) { group in
            for seed in seeds {
                group.addTask {
                    async let localDetails: TrackDetails? = RemoteTrackID.isRemote(seed.path)
                        ? nil
                        : TrackDetails.read(path: seed.path)
                    async let artist = self.resolveArtist(for: seed)
                    let details = await localDetails
                    let parsedYear = details?.year.flatMap(Int.init).flatMap { (1900...2100).contains($0) ? $0 : nil }
                    let cleanedGenre = details?.genre?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (cleanedGenre?.isEmpty == true ? nil : cleanedGenre, parsedYear, await artist)
                }
            }
            for await item in group {
                if let genre = item.genre { genreCounts[genre, default: 0] += 1 }
                if let year = item.year { years.append(year) }
                if let artist = item.artist, seenArtistIDs.insert(artist.id).inserted {
                    resolvedArtists.append(artist)
                }
            }
        }

        // If local files lacked genre/year tags, enrich from iTunes for the first few seeds.
        if genreCounts.isEmpty || years.isEmpty {
            await withTaskGroup(of: (String?, Int?).self) { group in
                for seed in seeds.prefix(3) {
                    group.addTask { await self.fetchSeedGenreAndYear(seed) }
                }
                for await (genre, year) in group {
                    if let genre, !genre.isEmpty { genreCounts[genre, default: 0] += 1 }
                    if let year { years.append(year) }
                }
            }
        }

        let seedTitles = uniqueOrdered(seeds.map(\.title).filter { !$0.isEmpty })
        let localArtists = uniqueOrdered(seeds.map(\.artist).filter { !$0.isEmpty })
        let seedArtists = localArtists.isEmpty ? uniqueOrdered(resolvedArtists.map(\.name)) : localArtists
        let topGenres = genreCounts
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(2)
            .map(\.key)
        let era = Self.formatEra(years)

        let summary = Self.buildSummary(artists: seedArtists, titles: seedTitles, genres: topGenres, era: era)
        let profile = SeedProfile(
            seedTitles: seedTitles,
            seedArtists: seedArtists,
            genres: topGenres,
            era: era,
            summary: summary
        )
        return SeedAnalysis(profile: profile, resolvedArtists: resolvedArtists)
    }

    private func resolveArtist(for seed: Track) async -> DeezerArtist? {
        // Try the full artist credit first so bands like "AC/DC" or "Earth, Wind & Fire"
        // aren't split before lookup; only split multi-artist strings if the full lookup misses.
        let fullArtist = seed.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let primaryPart = TrackMatcher.artistParts(seed.artist).first ?? ""
        var queries: [String] = []
        if !fullArtist.isEmpty { queries.append(fullArtist) }
        if !primaryPart.isEmpty, primaryPart.caseInsensitiveCompare(fullArtist) != .orderedSame {
            queries.append(primaryPart)
        }

        for query in queries {
            let cacheKey = TrackMatcher.normalizeArtist(query)
            if let cached = artistCache[cacheKey] { return cached }
            if let found = try? await searchArtist(query: query) {
                artistCache[cacheKey] = found
                return found
            }
        }
        let titleQuery = [fullArtist.isEmpty ? primaryPart : fullArtist, seed.title]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !titleQuery.isEmpty,
              let track = try? await searchTrack(query: titleQuery),
              let artist = track.artist else {
            return nil
        }
        artistCache[TrackMatcher.normalizeArtist(artist.name)] = artist
        return artist
    }

    // MARK: Diversity & Filtering

    private static func makeScoredCandidate(from item: DeezerTrack, score: Double) -> ScoredCandidate? {
        guard let rawTitle = item.title?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty,
              let rawArtist = item.artist?.name.trimmingCharacters(in: .whitespacesAndNewlines), !rawArtist.isEmpty else {
            return nil
        }
        // Drop obvious karaoke / tribute / instrumental noise from graph pools.
        let lowerTitle = rawTitle.lowercased()
        let noise = ["karaoke", "tribute", "backing track", "ringtone", "伴奏", "消音"]
        if noise.contains(where: { lowerTitle.contains($0) }) { return nil }

        let candidate = TrackCandidate(
            title: rawTitle,
            artist: rawArtist,
            album: item.album?.title,
            duration: item.duration.map(TimeInterval.init)
        )
        return ScoredCandidate(
            candidate: candidate,
            score: score + Double.random(in: 0...0.35),
            artistKey: TrackMatcher.normalizeArtist(rawArtist)
        )
    }

    private func diversify(
        _ pool: [ScoredCandidate],
        blockedKeys: Set<String>,
        limit: Int
    ) -> [TrackCandidate] {
        var bestByKey: [String: ScoredCandidate] = [:]
        for item in pool {
            let key = TrackMatcher.dedupeKey(item.candidate)
            guard !key.isEmpty, !blockedKeys.contains(key) else { continue }
            if bestByKey[key] == nil || item.score > bestByKey[key]!.score {
                bestByKey[key] = item
            }
        }
        var remaining = bestByKey.values.sorted { $0.score > $1.score }
        var picked: [TrackCandidate] = []
        var artistCounts: [String: Int] = [:]
        var recentArtists: [String] = []
        let maxPerArtist = 2

        while picked.count < limit, !remaining.isEmpty {
            // Prefer an artist not played in the last 2 slots and under cap.
            let chosenIndex = remaining.firstIndex { item in
                artistCounts[item.artistKey, default: 0] < maxPerArtist &&
                !recentArtists.suffix(2).contains(item.artistKey)
            } ?? remaining.firstIndex { item in
                artistCounts[item.artistKey, default: 0] < maxPerArtist
            }
            guard let index = chosenIndex else { break }
            let chosen = remaining.remove(at: index)
            picked.append(chosen.candidate)
            artistCounts[chosen.artistKey, default: 0] += 1
            recentArtists.append(chosen.artistKey)
        }
        return picked
    }

    // MARK: Deezer Graph Requests

    private func searchArtist(query: String) async throws -> DeezerArtist? {
        let data = try await deezerRequest(path: "search/artist", queryItems: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: "3"),
        ])
        let decoded = try JSONDecoder().decode(ArtistSearchResponse.self, from: data)
        return decoded.data?.first
    }

    private func searchTrack(query: String) async throws -> DeezerTrack? {
        let data = try await deezerRequest(path: "search/track", queryItems: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: "3"),
        ])
        let decoded = try JSONDecoder().decode(TrackSearchResponse.self, from: data)
        return decoded.data?.first
    }

    private func fetchRelatedArtists(artistID: Int) async throws -> [DeezerArtist] {
        if let cached = relatedCache[artistID] { return cached }
        let data = try await deezerRequest(path: "artist/\(artistID)/related", queryItems: [
            URLQueryItem(name: "limit", value: "12"),
        ])
        let list = try JSONDecoder().decode(ArtistSearchResponse.self, from: data).data ?? []
        relatedCache[artistID] = list
        return list
    }

    private func fetchTopTracks(artistID: Int) async throws -> [DeezerTrack] {
        if let cached = topTracksCache[artistID] { return cached }
        let data = try await deezerRequest(path: "artist/\(artistID)/top", queryItems: [
            URLQueryItem(name: "limit", value: "8"),
        ])
        let list = try JSONDecoder().decode(TrackSearchResponse.self, from: data).data ?? []
        topTracksCache[artistID] = list
        return list
    }

    private func fetchArtistRadio(artistID: Int) async throws -> [DeezerTrack] {
        if let cached = radioTracksCache[artistID] { return cached }
        let data = try await deezerRequest(path: "artist/\(artistID)/radio", queryItems: [
            URLQueryItem(name: "limit", value: "15"),
        ])
        let list = try JSONDecoder().decode(TrackSearchResponse.self, from: data).data ?? []
        radioTracksCache[artistID] = list
        return list
    }

    private func deezerRequest(path: String, queryItems: [URLQueryItem]) async throws -> Data {
        var components = URLComponents(string: "https://api.deezer.com/\(path)")!
        components.queryItems = queryItems
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 10
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ResolverError.invalidResponse
        }
        return data
    }

    // MARK: iTunes Enrichment & Fallback

    private func fetchSeedGenreAndYear(_ seed: Track) async -> (String?, Int?) {
        let term = [seed.artist, seed.title].filter { !$0.isEmpty }.joined(separator: " ")
        guard !term.isEmpty, let items = try? await iTunesSearch(term: term, limit: 3), let first = items.first else {
            return (nil, nil)
        }
        let year = first.releaseDate.flatMap { Int($0.prefix(4)) }.flatMap { (1900...2100).contains($0) ? $0 : nil }
        return (first.primaryGenreName, year)
    }

    private func fetchITunesFallback(
        profile: SeedProfile,
        seeds: [Track],
        blockedKeys: Set<String>,
        limit: Int
    ) async -> [TrackCandidate] {
        guard limit > 0 else { return [] }
        let terms = uniqueOrdered(
            profile.seedArtists.prefix(2).map { $0 } +
            profile.genres.prefix(1).map { $0 } +
            seeds.prefix(1).map(\.title)
        )
        var candidates: [TrackCandidate] = []
        var seen = blockedKeys
        for term in terms where !term.isEmpty {
            guard let items = try? await iTunesSearch(term: term, limit: 15) else { continue }
            for item in items {
                guard let title = item.trackName?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                      let artist = item.artistName?.trimmingCharacters(in: .whitespacesAndNewlines), !artist.isEmpty else {
                    continue
                }
                let candidate = TrackCandidate(
                    title: title,
                    artist: artist,
                    album: item.collectionName,
                    duration: item.trackTimeMillis.map { TimeInterval($0) / 1000 }
                )
                let key = TrackMatcher.dedupeKey(candidate)
                guard seen.insert(key).inserted else { continue }
                candidates.append(candidate)
                if candidates.count >= limit { return candidates }
            }
        }
        return candidates
    }

    private func iTunesSearch(term: String, limit: Int) async throws -> [ITunesItem] {
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 10
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ResolverError.invalidResponse
        }
        return try JSONDecoder().decode(ITunesSearchResponse.self, from: data).results
    }

    // MARK: Formatting Helpers

    private func uniqueOrdered(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items {
            let key = item.lowercased()
            if seen.insert(key).inserted { result.append(item) }
        }
        return result
    }

    private static func formatEra(_ years: [Int]) -> String? {
        guard !years.isEmpty else { return nil }
        let decades = Set(years.map { ($0 / 10) * 10 }).sorted()
        guard let first = decades.first, let last = decades.last else { return nil }
        if first == last { return "\(first)s" }
        return "\(first)s–\(last)s"
    }

    private static func buildSummary(artists: [String], titles: [String], genres: [String], era: String?) -> String {
        var parts: [String] = []
        if !artists.isEmpty {
            let shown = artists.prefix(2).joined(separator: ", ")
            parts.append(artists.count > 2 ? "\(shown) +\(artists.count - 2)" : shown)
        } else if let title = titles.first {
            parts.append(title)
        }
        if let genre = genres.first { parts.append(genre) }
        if let era { parts.append(era) }
        return parts.joined(separator: " · ")
    }
}
